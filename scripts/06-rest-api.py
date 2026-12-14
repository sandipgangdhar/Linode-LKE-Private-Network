# ======================================================================================
# VLAN IP Controller / IP Allocator (Flask) — Heavily Commented Reference Version
#
# What this service does (high level)
# -----------------------------------
# 1) Exposes a REST API (Flask) used by automation running on LKE worker nodes / VMs:
#      - POST /allocate   -> returns the next available VLAN IP from a given subnet
#      - POST /release    -> releases an IP back to the pool
#      - GET  /health     -> health checks (Linode API + etcd + system)
#      - GET  /api/v1/vlan-ips -> lists IPs currently recorded in etcd
#      - POST /api/v1/refresh  -> triggers a Kubernetes Job to re-sync IP usage from Linode
#      - GET  /api/v1/refresh/<job>/detail -> fetch refresh job status + logs
#
# 2) Uses etcd as the "source of truth" for IP allocation state, and uses Linode API as an
#    external validation source (to detect IPs already in-use by VLAN interfaces).
#
# Why etcd is used
# ----------------
# - Multiple clusters/nodes may request an IP concurrently.
# - etcd provides atomic compare-and-set transactions so only one requester can claim an IP.
#
# Important design notes (to avoid duplicate allocations)
# -------------------------------------------------------
# - **Canonical key format**: this version expects keys like /vlan/ip/<BARE_IP> (no CIDR).
#   Example: /vlan/ip/192.168.0.9
# - We still defensively check for older key formats that may include CIDR:
#   Example: /vlan/ip/192.168.0.9/24  OR /vlan/ip/192.168.0.9/24 as a single string
#   (depending on historical scripts).
# - We merge "used IPs" from:
#      A) etcd keys
#      B) Linode API VLAN interface ipam_address values
#   so we do not allocate an IP that is already set on any Linode config in the target region.
#
# Operational model
# -----------------
# - In production, this service is typically put behind a TLS terminator (Envoy/HAProxy/Nginx)
#   and/or a NodeBalancer. The Flask app itself can still listen on HTTP internally.
# - Make sure REGION and ETCD_ENDPOINTS are set (and consistent) wherever this runs.
#
# ======================================================================================

from flask import Flask, jsonify, request
from flask_cors import CORS
import os
import ipaddress
import sys
import time
import requests
import random
import signal
import configparser
import yaml
import uuid
import psutil
from datetime import datetime
from filelock import FileLock

import etcd3
from kubernetes import client, config

app = Flask(__name__)
CORS(app)

LOG_FILE = "/tmp/allocate-ip.log"
MAX_LOG_LINES = 1000
MAX_BACKOFF = 60

VLAN_IP_CACHE = {
    "ips": None,
    "timestamp": None,
    "ttl_seconds": int(os.getenv("CACHE_TTL_SECONDS", 0)),
}

REGION_CACHE = {"valid": False, "timestamp": None, "ttl_seconds": 3600}


def graceful_exit(signalnum, frame):
    log("INFO", f"Received signal {signalnum}. Shutting down gracefully...")
    sys.exit(0)


signal.signal(signal.SIGTERM, graceful_exit)
signal.signal(signal.SIGINT, graceful_exit)


# --------------------------------------------------------------------------------------
# validate_environment()
# ----------------------
# This is a "fail-fast" guard so the app does not start in a broken state.
# - REGION: used to scope Linode API queries to the correct region.
# - ETCD_ENDPOINTS: used to connect to etcd (comma-separated host:port list).
#
# If these are missing, the service exits immediately to avoid half-working behavior
# that can later cause incorrect allocations.
# --------------------------------------------------------------------------------------

def validate_environment():
    REGION = os.getenv("REGION")
    if not REGION:
        log("ERROR", "REGION environment variable not set.")
        sys.exit(1)
    if not os.getenv("ETCD_ENDPOINTS"):
        log("ERROR", "ETCD_ENDPOINTS environment variable not set.")
        sys.exit(1)
    log("INFO", "Environment validation passed.")


# --------------------------------------------------------------------------------------
# log(level, message)
# --------------------
# Leveled logging helper:
# - Prints to stdout (so logs are visible via systemd/docker/k8s logs)
# - Also writes to a local file with a lock, keeping only the last MAX_LOG_LINES lines.
# - Gated by LOG_LEVEL (env var, default INFO): a call below the configured threshold is
#   dropped before it ever reaches stdout, so DEBUG-level detail can be switched on for a
#   single deployment (LOG_LEVEL=DEBUG) without recompiling/redeploying code.
#
# File locking is used because Flask can run with multiple worker processes/threads, and
# without a lock the log file could become corrupted (interleaved writes).
# --------------------------------------------------------------------------------------

LOG_LEVELS = {"DEBUG": 10, "INFO": 20, "WARN": 30, "ERROR": 40}
_CONFIGURED_LOG_LEVEL = LOG_LEVELS.get(os.getenv("LOG_LEVEL", "INFO").strip().upper(), 20)


def log(level: str, message: str):
    level = level.upper()
    if LOG_LEVELS.get(level, 20) < _CONFIGURED_LOG_LEVEL:
        return

    timestamped_message = f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] [{level}] {message}"
    print(timestamped_message)
    sys.stdout.flush()

    try:
        with FileLock(LOG_FILE + ".lock"):
            lines = []
            if os.path.exists(LOG_FILE):
                with open(LOG_FILE, "r") as f:
                    lines = f.read().splitlines()

            lines.append(timestamped_message)
            lines = lines[-MAX_LOG_LINES:]

            with open(LOG_FILE, "w") as f:
                f.write("\n".join(lines) + "\n")
    except Exception as e:
        print(f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] [ERROR] Failed to write to log file: {str(e)}")


# --------------------------------------------------------------------------------------
# _sleep_with_backoff(base_backoff, attempt, jitter=True)
# ------------------------------------------------------
# Implements exponential backoff with optional jitter.
# Jitter is important in distributed systems to avoid the "thundering herd" problem where
# many clients retry at the same time and re-trigger rate limiting.
# --------------------------------------------------------------------------------------

def _sleep_with_backoff(base_backoff, attempt, jitter=True):
    wait_time = min(base_backoff * (2 ** (attempt - 1)), MAX_BACKOFF)
    if jitter:
        wait_time += random.uniform(0.1, 0.5)
    log("DEBUG", f"Waiting {wait_time:.2f}s before retrying...")
    time.sleep(wait_time)


# --------------------------------------------------------------------------------------
# api_request_with_retry(url, headers, ...)
# -----------------------------------------
# Wrapper around requests.get() that adds:
# - retries
# - exponential backoff
# - special handling for 429 rate limiting
#
# This is used for Linode API calls so transient failures don't cause allocation failures.
# --------------------------------------------------------------------------------------

class LinodeScanIncomplete(Exception):
    """Raised when the Linode VLAN-IP scan could not be completed.

    A partial scan is NOT safe to allocate from: any VLAN IP held by an
    instance we failed to read would look free, and /allocate could hand it
    to a second node (etcd's compare-and-swap only guards IPs etcd already
    knows about). Callers must fail the request (HTTP 503 - retried by
    03-script-ip-allocate.sh) rather than proceed on partial data.
    """


# Returned by api_request_with_retry() for an HTTP 404 - distinct from None
# (= retries exhausted / unusable response) so a caller can tell "this
# instance was deleted mid-scan, skip it" apart from "we don't know".
NOT_FOUND = {"_status": 404}


def api_request_with_retry(url, headers, retries=3, backoff=2, jitter=True):
    for attempt in range(1, retries + 1):
        try:
            response = requests.get(url, headers=headers, timeout=8)

            if response.status_code == 200:
                try:
                    return response.json()
                except ValueError:
                    log("ERROR", f"Invalid JSON response on attempt {attempt}: {response.text}")
                    return None

            if response.status_code == 404:
                return NOT_FOUND

            if response.status_code == 429:
                wait_time = int(response.headers.get("Retry-After", 5))
                log("WARN", f"Rate limited (429). Retrying after {wait_time}s (attempt {attempt}/{retries})")
                time.sleep(wait_time)
                continue

            if response.status_code >= 500:
                log("WARN", f"Server error {response.status_code} on attempt {attempt}. Retrying...")
                _sleep_with_backoff(backoff, attempt, jitter)
                continue

            log("WARN", f"API error {response.status_code} on attempt {attempt}. Retrying...")
            _sleep_with_backoff(backoff, attempt, jitter)

        except (requests.ConnectionError, requests.Timeout) as e:
            log("ERROR", f"Network error on attempt {attempt}: {str(e)}. Retrying...")
            _sleep_with_backoff(backoff, attempt, jitter)
        except requests.RequestException as e:
            log("ERROR", f"Unexpected error on attempt {attempt}: {str(e)}. Retrying...")
            _sleep_with_backoff(backoff, attempt, jitter)

    log("ERROR", f"API call failed after {retries} attempts.")
    return None


# --------------------------------------------------------------------------------------
# normalize_ip(s)
# ---------------
# Normalizes an IP string into the *bare IP* (no CIDR suffix).
# Examples:
#   '192.168.0.9'      -> '192.168.0.9'
#   '192.168.0.9/24'   -> '192.168.0.9'
#   ' 192.168.0.9/24 ' -> '192.168.0.9'
#
# This is critical because the system historically used mixed formats in etcd:
# sometimes keys stored 'IP', sometimes 'IP/CIDR'. Normalizing prevents logic bugs.
# --------------------------------------------------------------------------------------

def normalize_ip(s: str) -> str:
    """
    Normalize anything like '192.168.0.10', '192.168.0.10/24', ' 192.168.0.10/24 '
    into bare IP: '192.168.0.10'
    """
    if not s:
        return ""
    s = s.strip()
    return s.split("/", 1)[0].strip()


# --------------------------------------------------------------------------------------
# fetch_linode_token()
# --------------------
# Reads the Linode CLI config file to obtain the API token.
# Why not use env var?
# - In some deployments the Linode CLI token is already managed on the node and this
#   avoids storing the token in multiple places.
#
# NOTE: In hardened setups, you'd prefer passing the token via a Kubernetes Secret or
# environment variable rather than reading from a file path.
# --------------------------------------------------------------------------------------

def fetch_linode_token(config_file="/root/.linode-cli/linode-cli"):
    if not os.path.exists(config_file):
        log("ERROR", f"Configuration file {config_file} not found")
        return None

    cfg = configparser.ConfigParser()
    try:
        cfg.read(config_file)

        if "DEFAULT" not in cfg or "default-user" not in cfg["DEFAULT"]:
            log("ERROR", f"No 'default-user' found in {config_file}")
            return None

        default_user = cfg["DEFAULT"]["default-user"]
        if default_user not in cfg:
            log("ERROR", f"User profile '{default_user}' not found in {config_file}")
            return None

        token = cfg[default_user].get("token")
        if not token:
            log("ERROR", f"No token found for user '{default_user}' in {config_file}")
            return None

        return token
    except Exception as e:
        log("ERROR", f"Exception while reading configuration file: {str(e)}")
        return None


# --------------------------------------------------------------------------------------
# fetch_assigned_ips()
# --------------------
# Pulls VLAN IPs currently assigned in Linode *configs* for instances in the given REGION.
#
# Steps:
#   1) List instances in REGION (paginated)
#   2) For each instance, list configs
#   3) For each config, get config details
#   4) For each interface in config, if purpose == 'vlan', extract ipam_address
#
# Result:
#   Returns a list of BARE IPs, e.g. ['192.168.0.9', '192.168.0.10', ...]
#
# Caching:
#   VLAN_IP_CACHE is used to reduce API calls, but TTL is configurable via env var.
#   In your latest version CACHE_TTL_SECONDS=0 disables caching (always fresh).
# --------------------------------------------------------------------------------------

def fetch_assigned_ips():
    # Cache
    if (
        VLAN_IP_CACHE["ips"] is not None
        and VLAN_IP_CACHE["timestamp"] is not None
        and (datetime.now() - VLAN_IP_CACHE["timestamp"]).total_seconds() < VLAN_IP_CACHE["ttl_seconds"]
    ):
        log("INFO", "Using cached VLAN IPs")
        return VLAN_IP_CACHE["ips"]

    LINODE_TOKEN = fetch_linode_token()
    REGION = os.getenv("REGION")
    if not REGION:
        log("ERROR", "REGION environment variable not set")
        raise LinodeScanIncomplete("REGION environment variable not set")

    if not LINODE_TOKEN:
        log("ERROR", "Missing Linode Token")
        raise LinodeScanIncomplete("Missing Linode token")

    headers = {"Authorization": f"Bearer {LINODE_TOKEN}"}
    log("DEBUG", f"Fetching Linode instances in region: {REGION}")

    def _must(resp, what):
        # None = retries exhausted / unusable body. Never treat that as
        # "no VLAN IPs here" - see LinodeScanIncomplete.
        if resp is None:
            raise LinodeScanIncomplete(f"Linode API call failed: {what}")
        return resp

    vlan_ips = []
    page = 1
    total_pages = 1

    while page <= total_pages:
        url = f"https://api.linode.com/v4/linode/instances?page={page}&page_size=100"
        response = _must(
            api_request_with_retry(url, headers={**headers, "X-Filter": f'{{"region": "{REGION}"}}'}),
            f"list instances page {page}",
        )
        if response is NOT_FOUND or "data" not in response:
            raise LinodeScanIncomplete(f"Unexpected response listing instances page {page}")

        if page == 1:
            total_pages = response.get("pages", 1)
            log("DEBUG", f"Total pages of instances: {total_pages}")

        # NOTE: "data" key can be *present* but null (e.g. transient/odd API responses),
        # so checking "not in response" alone isn't enough — fall back to [] when falsy.
        for linode in (response.get("data") or []):
            linode_id = linode.get("id")
            if not linode_id:
                continue

            # Linode Interfaces (interface_generation == "linode", e.g. LKE
            # Enterprise worker nodes on k8s v1.35+): VLAN interfaces live
            # under /instances/{id}/interfaces, NOT in any config profile
            # (configs report "interfaces": null). Reading only configs here
            # would miss every such node's VLAN IP and let /allocate hand it
            # out again.
            if linode.get("interface_generation") == "linode":
                ifaces_url = f"https://api.linode.com/v4/linode/instances/{linode_id}/interfaces"
                ifaces = _must(api_request_with_retry(ifaces_url, headers=headers), f"interfaces of {linode_id}")
                if ifaces is NOT_FOUND:
                    continue  # deleted mid-scan - holds nothing
                for iface in (ifaces.get("interfaces") or ifaces.get("data") or []):
                    ipam = (iface.get("vlan") or {}).get("ipam_address")
                    ip = normalize_ip(ipam) if ipam else ""
                    if ip:
                        vlan_ips.append(ip)
                        log("DEBUG", f"Found VLAN IP from Linode interface: {ip} (linode {linode_id})")
                continue

            config_list_url = f"https://api.linode.com/v4/linode/instances/{linode_id}/configs"
            configs = _must(api_request_with_retry(config_list_url, headers=headers), f"configs of {linode_id}")
            if configs is NOT_FOUND:
                continue

            for c in (configs.get("data") or []):
                cid = c.get("id")
                if not cid:
                    continue

                config_view_url = f"https://api.linode.com/v4/linode/instances/{linode_id}/configs/{cid}"
                config_view = _must(api_request_with_retry(config_view_url, headers=headers), f"config {cid} of {linode_id}")
                if config_view is NOT_FOUND:
                    continue

                # NOTE: some Linode configs (e.g. legacy/non-interfaces-array configs)
                # return "interfaces": null rather than an empty list or omitting the key.
                # Guard against that so we don't crash with "'NoneType' object is not iterable".
                for iface in (config_view.get("interfaces") or []):
                    if iface.get("purpose") == "vlan":
                        ipam = iface.get("ipam_address")
                        if ipam:
                            ip = normalize_ip(ipam)
                            if ip:
                                vlan_ips.append(ip)
                                log("DEBUG", f"Found VLAN IP from Linode: {ip}")

        page += 1

    # Only a COMPLETE scan is ever cached (every failure path above raises
    # before reaching here).
    VLAN_IP_CACHE["ips"] = vlan_ips
    VLAN_IP_CACHE["timestamp"] = datetime.now()
    log("INFO", f"Total VLAN IPs fetched: {len(vlan_ips)}")
    return vlan_ips


# --------------------------------------------------------------------------------------
# system_health_check()
# ---------------------
# Basic local health signals:
# - load average vs CPU count
# - memory usage %
#
# This is used in /health so we can fail fast when the VM is overloaded.
# --------------------------------------------------------------------------------------

def system_health_check():
    load_avg = os.getloadavg()
    mem = psutil.virtual_memory()
    if load_avg[0] > os.cpu_count() * 2:
        log("WARN", "High system load detected")
        return False
    if mem.percent > 90:
        log("WARN", "High memory usage detected")
        return False
    return True


# --------------------------------------------------------------------------------------
# get_etcd_connection()
# ---------------------
# Connects to the first healthy etcd endpoint from ETCD_ENDPOINTS.
# - Accepts endpoints in 'host:port' or 'http(s)://host:port' forms.
# - Calls client.status() as a health check.
#
# NOTE:
# - This uses unauthenticated etcd connectivity. If etcd is secured with TLS/auth,
#   additional parameters are needed (ca_cert, cert/key, username/password).
# --------------------------------------------------------------------------------------

def get_etcd_connection():
    endpoints = os.getenv("ETCD_ENDPOINTS", "")
    if not endpoints:
        raise EnvironmentError("ETCD_ENDPOINTS not set in environment")

    for ep in endpoints.split(","):
        ep = ep.strip().replace("http://", "").replace("https://", "").rstrip("/")
        parts = ep.split(":")
        if len(parts) != 2:
            log("ERROR", f"Invalid ETCD endpoint format: {ep}. Expected format: host:port")
            continue

        host = parts[0]
        try:
            port = int(parts[1])
        except ValueError:
            log("ERROR", f"Port is not a valid integer in endpoint: {ep}")
            continue

        try:
            c = etcd3.client(host=host, port=port)
            c.status()
            # DEBUG, not INFO: this is called by /health on every liveness/
            # readiness probe (every few seconds) as well as /allocate and
            # /release - at INFO it drowned out everything else in the log
            # with a repeated "connected" line for the overwhelmingly common
            # case of nothing being wrong. A failed connection still logs at
            # WARN/ERROR below, unconditionally.
            log("DEBUG", f"Connected to etcd: {host}:{port}")
            return c
        except Exception as e:
            log("WARN", f"Failed to connect to etcd endpoint {host}:{port}: {str(e)}")
            continue

    raise ConnectionError("Unable to connect to any etcd endpoint")


# --------------------------------------------------------------------------------------
# get_etcd()
# ----------
# Similar to get_etcd_connection(), but intended for lightweight reads (listing IPs).
# It returns the first endpoint that responds to status().
# --------------------------------------------------------------------------------------

def get_etcd():
    endpoints = os.getenv("ETCD_ENDPOINTS", "").split(",")
    for ep in endpoints:
        ep = ep.strip().replace("http://", "").replace("https://", "").rstrip("/")
        if not ep:
            continue
        if ":" in ep:
            host, port = ep.split(":")
        else:
            host, port = ep, "2379"
        try:
            c = etcd3.client(host=host, port=int(port))
            c.status()
            return c
        except Exception:
            continue
    raise RuntimeError("No healthy etcd endpoints")


# --------------------------------------------------------------------------------------
# k8s_api()
# ---------
# Initializes Kubernetes API clients.
# - First tries in-cluster config (when running inside Kubernetes)
# - Falls back to local kubeconfig (when running on a workstation/VM with kubeconfig)
#
# This is used by /api/v1/refresh endpoints to create and inspect Kubernetes Jobs.
# --------------------------------------------------------------------------------------

def k8s_api():
    try:
        config.load_incluster_config()
    except Exception:
        config.load_kube_config()
    return client.BatchV1Api(), client.CoreV1Api()


# --------------------------------------------------------------------------------------
# reserved_set(ip_net)
# --------------------
# Returns a set of IPs that should never be allocated:
# - network address (e.g., 192.168.0.0)
# - broadcast address (e.g., 192.168.0.255)
# - the VLAN gateway
#
# The gateway defaults to the first usable host (e.g. 192.168.0.1) when VLAN_GATEWAY_IP
# is not set, since that is the overwhelmingly common convention. If your actual gateway
# is somewhere else in the subnet, set VLAN_GATEWAY_IP explicitly - otherwise this
# function has no way to know, and the real gateway address could otherwise be handed out
# to a node and collide with it at the network layer.
# --------------------------------------------------------------------------------------

def reserved_set(ip_net: ipaddress.IPv4Network) -> set:
    """
    Reserved:
      - network address (x.x.x.0)
      - broadcast address (x.x.x.255)
      - gateway: VLAN_GATEWAY_IP if configured, else the first usable host (x.x.x.1)
    """
    res = set()
    res.add(str(ip_net.network_address))
    res.add(str(ip_net.broadcast_address))

    configured_gateway = os.getenv("VLAN_GATEWAY_IP", "").strip()
    if configured_gateway:
        res.add(normalize_ip(configured_gateway))
    else:
        hosts = list(ip_net.hosts())
        if hosts:
            res.add(str(hosts[0]))
    return res



# --------------------------------------------------------------------------------------
# External IPAM backend (IP_ALLOCATOR=ipam)
# -----------------------------------------
# Optional. Instead of choosing an address itself, /allocate claims one from a VLAN
# IPAM service (one per Linode account, shared by every cluster/host on the VLAN),
# via its idempotent POST /api/v1/claim. This is what makes a VLAN shared by several
# clusters safe without carving disjoint SUBNETs: each cluster's etcd only knows its
# own allocations, the IPAM knows all of them.
#
#   IP_ALLOCATOR          "etcd" (default, historical behavior) or "ipam"
#   IPAM_URL              one address, or several comma-separated, tried in order:
#                         e.g. "http://<ipam-vlan-ip>:8080,https://<ipam-public-ip>"
#   IPAM_TLS_FINGERPRINT  "sha256:<hex>" of the IPAM's certificate (as printed by
#                         `python3 -m ipam tls-cert`). Required for an https:// address
#                         unless its certificate is signed by a public CA.
#   IPAM_API_TOKEN        operator-role token (Secret)
#   IPAM_NETWORK_LABEL    network label registered in the IPAM (default: VLAN_LABEL)
#   IPAM_ACCOUNT          IPAM account name, if the IPAM serves more than one
#   IPAM_TIMEOUT_SECONDS  per-request timeout (default 90; a claim scans Linode live)
#
# Why a list: before post-migration-consolidate.sh this controller runs on infra-pool,
# which has no VLAN (and, on LKE Standard, no VPC either), so it reaches the IPAM over
# its VPC address (LKE-E) or its public HTTPS address (LKE Standard). After migration
# it runs on vlan-ready nodes and reaches the IPAM's VLAN address. Put the VLAN address
# first: an address that cannot be connected to (connect timeout IPAM_CONNECT_TIMEOUT)
# falls through to the next. Only a connection failure falls through - an IPAM that
# answered (any HTTP status) or timed out mid-request is the same IPAM behind every
# address, so the answer is used as-is (all IPAM calls are idempotent anyway).
# Plain http:// to a public IP is refused (the token would cross the internet in clear).
# The certificate fingerprint is checked during the TLS handshake, before any request
# bytes (and so the token) are sent.
#
# The claim key is "lke-<LKE_CLUSTER_ID>-<linode_id>": the same Linode always gets
# the same IP back (a retried or restarted onboarding never takes a second one), and
# a replacement node (same name, new Linode) gets its own. The claim is bound to the
# Linode at creation, so the IPAM frees it when that Linode is deleted - this
# project's reconciler does not release anything in this mode.
# Failure mapping (03-script-ip-allocate.sh retries anything but 400/404): IPAM
# unreachable / 5xx / approval pending -> 503; network not registered or bad token
# -> 500 with the IPAM's own message; network full / conflict -> 409. No etcd
# /vlan/ip key is written in this mode.
# --------------------------------------------------------------------------------------
import threading

IPAM_CLAIM_LOCK = threading.Lock()


def ip_allocator_mode() -> str:
    return (os.getenv("IP_ALLOCATOR", "etcd") or "etcd").strip().lower()


def ipam_claim_key(linode_id) -> str:
    return f"lke-{os.getenv('LKE_CLUSTER_ID', '').strip() or 'unknown'}-{linode_id}"


def ipam_network_label() -> str:
    return os.getenv("IPAM_NETWORK_LABEL", "").strip() or os.getenv("VLAN_LABEL", "").strip()


def ipam_headers() -> dict:
    return {"Authorization": f"Bearer {os.getenv('IPAM_API_TOKEN', '').strip()}",
            "Content-Type": "application/json"}


IPAM_CONNECT_TIMEOUT = 5   # seconds; an unreachable address falls through to the next one this fast


def ipam_urls() -> list:
    return [u.strip().rstrip("/") for u in os.getenv("IPAM_URL", "").split(",") if u.strip()]


def ipam_tls_fingerprint() -> str:
    """IPAM_TLS_FINGERPRINT as bare lowercase hex ('sha256:' prefix and ':' separators dropped)."""
    fp = os.getenv("IPAM_TLS_FINGERPRINT", "").strip().lower()
    if fp.startswith("sha256:"):
        fp = fp[len("sha256:"):]
    return fp.replace(":", "")


def ipam_timeout() -> int:
    try:
        return int(os.getenv("IPAM_TIMEOUT_SECONDS", "90") or 90)
    except ValueError:
        return 90


def ipam_url_problem(url):
    """Why this IPAM_URL entry is unusable, or None."""
    from urllib.parse import urlparse
    try:
        u = urlparse(url)
        host = u.hostname
    except ValueError:
        return f"{url!r} is not a valid URL"
    if u.scheme not in ("http", "https") or not host:
        return f"{url!r} must look like http://<private-ip>:<port> or https://<host>"
    if u.scheme == "http":
        try:
            ip = ipaddress.ip_address(host)
        except ValueError:
            return None      # a DNS name: cannot tell, allowed
        if ip.is_global:
            return (f"{url!r} is plain HTTP to a public address - the API token would cross the internet "
                    f"unencrypted. Use the IPAM's https:// listener (IPAM_TLS_LISTEN) with IPAM_TLS_FINGERPRINT.")
    return None


def ipam_interface_prefix():
    """IPAM_INTERFACE_PREFIX (optional, e.g. "23"): the prefix length configured on the node's VLAN
    interface instead of the IPAM network's own. The IPAM's address is kept; only the prefix changes.
    For clusters whose existing nodes use a narrower block than the IPAM network (e.g. /23 nodes on a
    /12 Tether network, with ROUTE_LIST sending the rest of the /12 via a gateway): with the IPAM's /12
    a new node would treat the whole /12 as directly reachable, so its replies to /23 nodes would skip
    the gateway their requests came through (asymmetric routing), and its connected /12 would overlap
    ROUTE_LIST's /12 entry. Unset = the IPAM's prefix. Returns None (unset), the int, or -1 (invalid)."""
    raw = os.getenv("IPAM_INTERFACE_PREFIX", "").strip().lstrip("/")
    if not raw:
        return None
    return int(raw) if raw.isdigit() else -1


def ipam_interface_prefix_problem():
    p = ipam_interface_prefix()
    if p is not None and not 8 <= p <= 30:
        return 'IPAM_INTERFACE_PREFIX must be a prefix length between 8 and 30 (e.g. "23")'
    return None


def ipam_check_config():
    """Returns an error string if IPAM mode is misconfigured, else None."""
    missing = [k for k in ("IPAM_URL", "IPAM_API_TOKEN", "REGION", "LKE_CLUSTER_ID") if not os.getenv(k, "").strip()]
    if not ipam_network_label():
        missing.append("IPAM_NETWORK_LABEL (or VLAN_LABEL)")
    if missing:
        return "IP_ALLOCATOR=ipam but these are not set: " + ", ".join(missing)
    for url in ipam_urls():
        problem = ipam_url_problem(url)
        if problem:
            return "IPAM_URL: " + problem
    if ipam_interface_prefix_problem():
        return ipam_interface_prefix_problem()
    fp = ipam_tls_fingerprint()
    if fp and (len(fp) != 64 or any(c not in "0123456789abcdef" for c in fp)):
        return "IPAM_TLS_FINGERPRINT must be sha256:<64 hex digits>, as printed by `python3 -m ipam tls-cert`"
    return None


class _PinnedTLSAdapter(requests.adapters.HTTPAdapter):
    """HTTPS that trusts exactly one certificate: urllib3 compares the server certificate's
    SHA-256 with assert_fingerprint during the handshake and aborts on a mismatch, before any
    request is sent. CA/hostname checks are not needed then (a self-signed IPAM cert is fine)."""

    def __init__(self, fingerprint):
        self._fingerprint = fingerprint
        super().__init__()

    def init_poolmanager(self, *args, **kwargs):
        kwargs["assert_fingerprint"] = self._fingerprint
        return super().init_poolmanager(*args, **kwargs)


_IPAM_PINNED = {"fp": None, "session": None}
_IPAM_PINNED_LOCK = threading.Lock()


def _ipam_pinned_session(fingerprint):
    with _IPAM_PINNED_LOCK:
        if _IPAM_PINNED["fp"] != fingerprint:
            s = requests.Session()
            s.trust_env = False          # no proxy from the environment: the pin must apply to the IPAM itself
            s.mount("https://", _PinnedTLSAdapter(fingerprint))
            _IPAM_PINNED.update(fp=fingerprint, session=s)
        return _IPAM_PINNED["session"]


def _ipam_send(method, url, **kw):
    fp = ipam_tls_fingerprint()
    if url.lower().startswith("https://") and fp:
        return _ipam_pinned_session(fp).request(method.upper(), url, verify=False, **kw)
    return getattr(requests, method.lower())(url, **kw)


class IpamUnreachable(Exception):
    pass


def _ipam_tls_failure_reason(url, err):
    """Turn a TLS failure into an actionable message. With a pinned fingerprint, fetch the
    certificate the address actually presents (handshake only - nothing is sent) and name both."""
    fp = ipam_tls_fingerprint()
    if not fp:
        return f"TLS check failed (certificate not trusted - set IPAM_TLS_FINGERPRINT for a self-signed IPAM): {err}"
    from urllib.parse import urlparse
    import hashlib
    import ssl as _ssl
    try:
        u = urlparse(url)
        pem = _ssl.get_server_certificate((u.hostname, u.port or 443), timeout=IPAM_CONNECT_TIMEOUT)
        got = hashlib.sha256(_ssl.PEM_cert_to_DER_cert(pem)).hexdigest()
    except Exception:  # noqa: BLE001 - diagnostics only
        got = None
    if got and got != fp:
        return (f"IPAM certificate changed: expected IPAM_TLS_FINGERPRINT sha256:{fp}, the server presents sha256:{got}. "
                f"If the IPAM's certificate was really replaced, update IPAM_TLS_FINGERPRINT; otherwise this is not the IPAM.")
    return f"TLS check failed: {err}"


def ipam_call(method, path, read_timeout=None, **kw):
    """Send one IPAM request, trying each IPAM_URL address in order. Returns (response, base_url).
    Falls through to the next address only on a connection failure (refused, unreachable, connect
    timeout, TLS/fingerprint failure); raises IpamUnreachable when none could be connected to.
    A read timeout is raised as-is (requests.Timeout): the IPAM was reached and may still act."""
    errors = []
    for base in ipam_urls():
        try:
            r = _ipam_send(method, base + path, timeout=(IPAM_CONNECT_TIMEOUT, read_timeout or ipam_timeout()), **kw)
            return r, base
        except requests.exceptions.SSLError as e:
            reason = _ipam_tls_failure_reason(base, e)
            log("ERROR", f"IPAM {base}: {reason}")
            errors.append(f"{base}: {reason}")
        except requests.ConnectionError as e:     # includes ConnectTimeout
            log("DEBUG", f"IPAM {base} not reachable: {e}")
            errors.append(f"{base}: {type(e).__name__}")
    raise IpamUnreachable("no IPAM address reachable (" + "; ".join(errors or ["IPAM_URL is empty"]) + ")")


def allocate_from_ipam(linode_id, node_name):
    """Claim this node's VLAN IP from the external IPAM. Returns (flask_response, http_status)."""
    err = ipam_check_config()
    if err:
        log("ERROR", err)
        return jsonify({"error": err}), 500
    try:
        linode_id = int(str(linode_id).strip())
    except (TypeError, ValueError):
        msg = ("IP_ALLOCATOR=ipam needs the requesting node's linode_id (sent by "
               "03-script-ip-allocate.sh from this release on); got none")
        log("ERROR", msg)
        return jsonify({"error": msg}), 400

    key = ipam_claim_key(linode_id)
    body = {
        "vlan": ipam_network_label(),
        "region": os.getenv("REGION", "").strip(),
        "kind": "vlan",
        "request_id": key,
        "hostname": node_name or key,
        "linode_id": linode_id,
        "linode_label": node_name or str(linode_id),
        "description": f"LKE cluster {os.getenv('LKE_CLUSTER_ID', '').strip()} node {node_name or linode_id} (vlan-ip-controller)",
    }
    if os.getenv("IPAM_ACCOUNT", "").strip():
        body["account"] = os.getenv("IPAM_ACCOUNT", "").strip()
    # One claim at a time per replica: each claim makes the IPAM scan the region's
    # instances live, so a burst of parallel claims multiplies Linode API load.
    with IPAM_CLAIM_LOCK:
        try:
            r, base = ipam_call("POST", "/api/v1/claim", json=body, headers=ipam_headers())
        except IpamUnreachable as e:
            log("ERROR", f"IPAM claim for {key}: {e}")
            return jsonify({"error": f"IPAM unreachable, retry later: {e}"}), 503
        except requests.RequestException as e:
            log("ERROR", f"IPAM claim for {key}: request failed: {e}")
            return jsonify({"error": f"IPAM request failed, retry later: {e}"}), 503
        log("DEBUG", f"IPAM claim for {key} answered by {base}")
    try:
        data = r.json()
    except ValueError:
        data = {}
    if not isinstance(data, dict):
        data = {}
    ipam_msg = data.get("error") or data.get("message") or (r.text or "")[:300]

    if r.status_code == 202:
        msg = (f"IPAM requires approval for network {body['vlan']} (request {data.get('request_id')}). "
               "Use an operator-role token and a network without requires_approval.")
        log("ERROR", f"IPAM claim for {key}: {msg}")
        return jsonify({"error": msg}), 503
    if r.status_code in (401, 403):
        msg = f"IPAM rejected the token (HTTP {r.status_code}): {ipam_msg}. IPAM_API_TOKEN must be an operator-role token."
        log("ERROR", f"IPAM claim for {key}: {msg}")
        return jsonify({"error": msg}), 500
    if r.status_code == 404:
        msg = f"IPAM: {ipam_msg} (register network {body['vlan']} / {body['region']} in the IPAM)"
        log("ERROR", f"IPAM claim for {key}: {msg}")
        return jsonify({"error": msg}), 500
    if r.status_code >= 500:
        log("ERROR", f"IPAM claim for {key}: HTTP {r.status_code}: {ipam_msg}")
        return jsonify({"error": f"IPAM error HTTP {r.status_code}, retry later: {ipam_msg}"}), 503
    if r.status_code == 409 and "full" in ipam_msg.lower():
        msg = (f"IPAM network {body['vlan']} ({body['region']}) is full: {ipam_msg}. Free or add addresses in the "
               "IPAM - this is not a configuration error.")
        log("ERROR", f"IPAM claim for {key}: {msg}")
        return jsonify({"error": msg}), 409
    if r.status_code != 200:
        log("ERROR", f"IPAM claim for {key} refused (HTTP {r.status_code}): {ipam_msg}")
        return jsonify({"error": f"IPAM refused the claim (HTTP {r.status_code}): {ipam_msg}"}), 409

    try:
        iface = ipaddress.ip_interface(str(data.get("ipam_address") or "").strip())
        if iface.network.prefixlen == iface.max_prefixlen:
            raise ValueError("no prefix")
    except ValueError:
        msg = f"IPAM returned no usable ipam_address: {str(data)[:300]}"
        log("ERROR", f"IPAM claim for {key}: {msg}")
        return jsonify({"error": msg}), 503
    bare, prefix = str(iface.ip), iface.network.prefixlen

    override = ipam_interface_prefix()
    if override is not None:
        problem = ipam_interface_prefix_problem()
        if not problem and override < prefix:
            problem = (f"IPAM_INTERFACE_PREFIX /{override} is wider than the IPAM network's own /{prefix} "
                       f"({bare}/{prefix}) - it may only narrow the prefix")
        if problem:
            log("ERROR", f"IPAM claim for {key}: {problem}")
            return jsonify({"error": problem}), 500
        if override != prefix:
            log("INFO", f"IPAM returned {bare}/{prefix}; configuring /{override} on the interface (IPAM_INTERFACE_PREFIX)")
        prefix = override

    wide_cidr = os.getenv("VLAN_CIDR", "").strip()
    if wide_cidr:
        try:
            wide_net = ipaddress.ip_network(wide_cidr, strict=False)
        except ValueError:
            return jsonify({"error": "Invalid VLAN_CIDR env variable"}), 500
        if iface.ip not in wide_net:
            msg = f"IPAM returned {bare}, which is outside VLAN_CIDR {wide_cidr} - IPAM network and VLAN_CIDR disagree"
            log("ERROR", msg)
            return jsonify({"error": msg}), 500

    log("INFO", f"SUCCESS: IPAM {'claimed' if data.get('created', True) else 'returned existing claim'} "
               f"{bare}/{prefix} for Linode {linode_id} ({node_name or '-'}), key {key}, live check: {data.get('live_check', '-')}")
    return jsonify({"allocated_ip": f"{bare}/{prefix}", "ip": bare, "cidr": f"/{prefix}", "source": "ipam"}), 200


# --------------------------------------------------------------------------------------
# IPAM release backstop (POST /api/v1/ipam/reconcile, called by 11-vlan-ip-reconciler.sh)
# ----------------------------------------------------------------------------------
# The IPAM frees a node's claim itself when Linode reports the node's deletion. This is
# the second, independent path, so a missed or delayed event can never leak an address:
# every claim THIS cluster made (request_id "lke-<LKE_CLUSTER_ID>-<linode_id>") whose
# Linode answers a definite 404 is released - but only after it has looked gone on two
# runs at least min_confirm_age_seconds apart (first-seen time in etcd, like the etcd-mode
# reconciler), and never more than max_release per run. Anything that is not a clean 404
# (401/403/5xx/timeout) counts as "unknown" and is never released. Claims of other
# clusters/hosts on the same network are never touched.
# --------------------------------------------------------------------------------------
IPAM_CANDIDATE_PREFIX = "/vlan-ip-reconciler/ipam-candidate/"
IPAM_RECONCILE_LOCK = threading.Lock()


def _ipam_get(path):
    try:
        r, _ = ipam_call("GET", path, headers=ipam_headers())
    except IpamUnreachable as e:
        raise RuntimeError(str(e))
    if r.status_code != 200:
        raise RuntimeError(f"IPAM GET {path} -> HTTP {r.status_code}: {(r.text or '')[:200]}")
    return r.json()


def linode_instance_state(linode_id, token):
    """'present', 'gone' (a definite 404) or 'unknown' (anything else - never acted on)."""
    try:
        r = requests.get(f"https://api.linode.com/v4/linode/instances/{int(linode_id)}",
                         headers={"Authorization": f"Bearer {token}"}, timeout=15)
    except requests.RequestException:
        return "unknown"
    if r.status_code == 200:
        return "present"
    if r.status_code == 404:
        return "gone"
    return "unknown"


def ipam_reconcile(min_age, max_release, dry_run=False):
    err = ipam_check_config()
    if err:
        return {"error": err}, 500
    token = os.getenv("LINODE_TOKEN", "").strip() or fetch_linode_token()
    if not token:
        return {"error": "No Linode API token available to verify instances"}, 500
    label, region = ipam_network_label(), os.getenv("REGION", "").strip()
    account = os.getenv("IPAM_ACCOUNT", "").strip() or "default"
    prefix = f"lke-{os.getenv('LKE_CLUSTER_ID', '').strip()}-"
    try:
        nets = [v for v in _ipam_get("/api/vlans") if v.get("label") == label and v.get("region") == region
                and (v.get("account") or "default") == account and (v.get("kind") or "vlan") == "vlan"]
        if len(nets) != 1:
            return {"error": f"IPAM network {label} / {region} / {account}: found {len(nets)}, expected 1"}, 500
        claims = [i for i in _ipam_get(f"/api/vlans/{nets[0]['id']}").get("ips", [])
                  if str(i.get("request_id") or "").startswith(prefix)]
    except (requests.RequestException, RuntimeError, ValueError) as e:
        log("ERROR", f"IPAM reconcile: cannot read claims from the IPAM: {e}")
        return {"error": f"IPAM unreachable or unreadable: {e}"}, 503

    etcd = get_etcd_connection()
    seen = {meta.key.decode()[len(IPAM_CANDIDATE_PREFIX):]: v.decode()
            for v, meta in etcd.get_prefix(IPAM_CANDIDATE_PREFIX)}
    now_ts = int(time.time())
    out = {"claims": len(claims), "present": 0, "unknown": [], "candidates": [], "released": [],
           "release_failed": [], "dry_run": bool(dry_run)}
    confirmed, still = [], set()
    for c in claims:
        rid = c["request_id"]
        lid = c.get("linode_id") or rid[len(prefix):]
        state = linode_instance_state(lid, token) if str(lid).isdigit() else "unknown"
        if state == "present":
            out["present"] += 1
            continue
        if state == "unknown":
            out["unknown"].append(rid)
            still.add(rid)          # keep its first-seen time; decide on a later run
            continue
        still.add(rid)
        first = seen.get(rid)
        if not (first or "").isdigit():
            if not dry_run:
                etcd.transaction(compare=[], success=[etcd.transactions.put(IPAM_CANDIDATE_PREFIX + rid, str(now_ts))],
                                 failure=[])
            out["candidates"].append({"request_id": rid, "address": c.get("address"), "age": 0})
            log("INFO", f"IPAM reconcile: Linode {lid} ({rid}, {c.get('address')}) is gone - first sighting, "
                        f"will release after {min_age}s if still gone.")
            continue
        age = now_ts - int(first)
        if age >= min_age:
            confirmed.append(c)
        else:
            out["candidates"].append({"request_id": rid, "address": c.get("address"), "age": age})
    for rid in set(seen) - still:   # came back, or released elsewhere (normally by the IPAM's own events)
        if not dry_run:
            etcd.delete(IPAM_CANDIDATE_PREFIX + rid)

    if len(confirmed) > max_release:
        log("WARN", f"IPAM reconcile: {len(confirmed)} claims confirmed gone - above the safety cap of "
                    f"{max_release}. Releasing none; investigate.")
        out["capped"] = len(confirmed)
        return out, 200
    for c in confirmed:
        rid = c["request_id"]
        if dry_run:
            out["released"].append({"request_id": rid, "address": c.get("address"), "dry_run": True})
            continue
        params = {"vlan": label, "region": region, "request_id": rid, "kind": "vlan"}
        if os.getenv("IPAM_ACCOUNT", "").strip():
            params["account"] = os.getenv("IPAM_ACCOUNT", "").strip()
        try:
            r, _ = ipam_call("DELETE", "/api/v1/claim", params=params, headers=ipam_headers())
            ok = r.status_code == 200
        except (IpamUnreachable, requests.RequestException) as e:
            ok, r = False, None
            log("ERROR", f"IPAM reconcile: release of {rid} failed: {e}")
        if ok:
            etcd.delete(IPAM_CANDIDATE_PREFIX + rid)
            out["released"].append({"request_id": rid, "address": c.get("address")})
            log("INFO", f"IPAM reconcile: released {c.get('address')} ({rid}) - its Linode is gone.")
        else:
            out["release_failed"].append(rid)
            if r is not None:
                log("ERROR", f"IPAM reconcile: release of {rid} -> HTTP {r.status_code}: {(r.text or '')[:200]}")
    return out, 200


@app.route("/api/v1/ipam/reconcile", methods=["POST"])
def ipam_reconcile_route():
    if ip_allocator_mode() != "ipam":
        return jsonify({"error": "IP_ALLOCATOR is not ipam"}), 409
    data = request.get_json(silent=True) or {}
    try:
        min_age = int(data.get("min_confirm_age_seconds", 900))
        max_release = int(data.get("max_release", 20))
    except (TypeError, ValueError):
        return jsonify({"error": "min_confirm_age_seconds and max_release must be integers"}), 400
    if not IPAM_RECONCILE_LOCK.acquire(blocking=False):
        return jsonify({"error": "an IPAM reconcile pass is already running"}), 409
    try:
        body, code = ipam_reconcile(min_age, max_release, bool(data.get("dry_run")))
    except Exception as e:  # noqa: BLE001 - etcd/unexpected: report, never half-act silently
        log("ERROR", f"IPAM reconcile failed: {e}")
        body, code = {"error": str(e)}, 500
    finally:
        IPAM_RECONCILE_LOCK.release()
    return jsonify(body), code


def ipam_probe_paths():
    """Check every IPAM_URL address separately (GET /api/me with the token). Diagnostics only."""
    out = []
    for base in ipam_urls():
        entry = {"url": base, "reachable": False}
        try:
            r = _ipam_send("GET", base + "/api/me", headers=ipam_headers(), timeout=(IPAM_CONNECT_TIMEOUT, 15))
            entry["reachable"] = True
            entry["http_status"] = r.status_code
            if r.status_code == 200:
                try:
                    entry["role"] = (r.json() or {}).get("role")
                except ValueError:
                    entry["role"] = None
        except requests.exceptions.SSLError as e:
            entry["error"] = _ipam_tls_failure_reason(base, e)
        except requests.RequestException as e:
            entry["error"] = f"{type(e).__name__}: {e}"
        entry["ok"] = entry.get("http_status") == 200 and entry.get("role") in ("operator", "admin")
        out.append(entry)
    return out


@app.get("/api/v1/ipam/paths")
def ipam_paths_route():
    if ip_allocator_mode() != "ipam":
        return jsonify({"error": "IP_ALLOCATOR is not ipam"}), 409
    err = ipam_check_config()
    if err:
        return jsonify({"error": err}), 500
    return jsonify({"node": os.getenv("NODE_NAME", ""), "paths": ipam_probe_paths()}), 200


def ipam_startup_check():
    """Log (never fail) which IPAM addresses are reachable and the token's role, at startup."""
    if ip_allocator_mode() != "ipam":
        return
    err = ipam_check_config()
    if err:
        log("ERROR", err)
        return
    paths = ipam_probe_paths()
    for p in paths:
        if p["ok"]:
            log("INFO", f"IP_ALLOCATOR=ipam: IPAM reachable at {p['url']}, token role '{p['role']}', network {ipam_network_label()}.")
        elif p.get("http_status") == 200:
            log("WARN", f"IP_ALLOCATOR=ipam: token role at {p['url']} is '{p.get('role')}', claims will need approval - use an operator token.")
        elif p["reachable"]:
            log("WARN", f"IP_ALLOCATOR=ipam: IPAM at {p['url']} answered HTTP {p['http_status']} - check IPAM_API_TOKEN.")
        else:
            log("INFO" if len(paths) > 1 else "WARN", f"IP_ALLOCATOR=ipam: IPAM not reachable at {p['url']} from here ({p.get('error')}).")
    if not any(p["ok"] for p in paths):
        log("WARN", "IP_ALLOCATOR=ipam: no IPAM address usable yet; allocations return 503 until one is.")

# --------------------------------------------------------------------------------------
# POST /allocate
# --------------
# Input:
#   {"subnet": "192.168.0.0/24"}
#
# Output (success):
#   {
#     "allocated_ip": "192.168.0.9/24",
#     "ip": "192.168.0.9",
#     "cidr": "/24"
#   }
#
# The returned "cidr" normally comes from `subnet`'s own prefix. If the optional
# VLAN_CIDR env var is set, it instead comes from VLAN_CIDR's prefix (with `subnet`
# validated as nested inside it) - see VLAN_CIDR handling below for why: `subnet` may
# be a deliberately narrower allocation pool than the VLAN's real physical extent.
#
# Allocation flow (very important):
# 1) Parse subnet -> iterate candidate host IPs
# 2) Build a "used set" from:
#      a) etcd keys (/vlan/ip/<ip> and possibly /vlan/ip/<ip>/<cidr>)
#      b) Linode API (existing VLAN ipam_address values)
# 3) For each candidate IP not reserved/not used:
#      - Try etcd transaction:
#          compare version(/vlan/ip/<ip>) == 0 AND version(/vlan/ip/<ip>/<cidr>) == 0
#          then put /vlan/ip/<ip> = YAML payload
#      - If transaction succeeds, return that IP.
#
# The compare-and-put (transaction) is what prevents two requesters from claiming the
# same IP simultaneously.
# --------------------------------------------------------------------------------------

@app.route("/allocate", methods=["POST"])
# --------------------------------------------------------------------------------------
# POST /allocate
# --------------
# Input:
#   {"subnet": "192.168.0.0/24"}
#
# Output (success):
#   {
#     "allocated_ip": "192.168.0.9/24",
#     "ip": "192.168.0.9",
#     "cidr": "/24"
#   }
#
# The returned "cidr" normally comes from `subnet`'s own prefix. If the optional
# VLAN_CIDR env var is set, it instead comes from VLAN_CIDR's prefix (with `subnet`
# validated as nested inside it) - see VLAN_CIDR handling below for why: `subnet` may
# be a deliberately narrower allocation pool than the VLAN's real physical extent.
#
# Allocation flow (very important):
# 1) Parse subnet -> iterate candidate host IPs
# 2) Build a "used set" from:
#      a) etcd keys (/vlan/ip/<ip> and possibly /vlan/ip/<ip>/<cidr>)
#      b) Linode API (existing VLAN ipam_address values)
# 3) For each candidate IP not reserved/not used:
#      - Try etcd transaction:
#          compare version(/vlan/ip/<ip>) == 0 AND version(/vlan/ip/<ip>/<cidr>) == 0
#          then put /vlan/ip/<ip> = YAML payload
#      - If transaction succeeds, return that IP.
#
# The compare-and-put (transaction) is what prevents two requesters from claiming the
# same IP simultaneously.
# --------------------------------------------------------------------------------------

def allocate_ip():
    try:
        data = request.get_json(silent=True) or {}
        subnet = data.get("subnet")
        if not subnet:
            log("ERROR", "Subnet not provided")
            return jsonify({"error": "Subnet not provided"}), 400

        REGION = os.getenv("REGION")
        if not REGION:
            log("ERROR", "REGION not provided")
            return jsonify({"error": "Region not provided"}), 400

        if ip_allocator_mode() == "ipam":
            return allocate_from_ipam(data.get("linode_id"), (data.get("node_name") or "").strip())

        try:
            ip_net = ipaddress.ip_network(subnet, strict=False)
            cidr_suffix = f"/{ip_net.prefixlen}"
        except ValueError:
            log("ERROR", "Invalid subnet format")
            return jsonify({"error": "Invalid subnet format"}), 400

        # VLAN_CIDR (optional): the VLAN's real, full physical CIDR, distinct from
        # `subnet` above (which stays purely an *allocation pool* - the range this
        # request picks a host address FROM). Without this, a `subnet` narrower than
        # the VLAN's real extent (e.g. deliberately scoped to dodge another party's
        # reserved sub-block on the same VLAN) would leak into the interface's actual
        # prefix too, since `cidr_suffix` used to come from `subnet` unconditionally -
        # any address outside that narrow prefix would be unreachable at the kernel
        # routing level even though it's on the same physical VLAN segment. See
        # git history / HANDOVER-style notes for the live bug this fixes.
        wide_cidr = os.getenv("VLAN_CIDR", "").strip()
        wide_net = ip_net
        if wide_cidr:
            try:
                wide_net = ipaddress.ip_network(wide_cidr, strict=False)
            except ValueError:
                log("ERROR", f"Invalid VLAN_CIDR env value: {wide_cidr}")
                return jsonify({"error": "Invalid VLAN_CIDR env variable"}), 500

            if not (ip_net.subnet_of(wide_net) or ip_net == wide_net):
                msg = f"SUBNET {subnet} is not nested inside VLAN_CIDR {wide_cidr}"
                log("ERROR", msg)
                return jsonify({"error": msg}), 400

            cidr_suffix = f"/{wide_net.prefixlen}"

        etcd = get_etcd_connection()

        # ---- Build used IP set from etcd (normalize BOTH old + new styles) ----
        etcd_used_bare = set()
        for _value, meta in etcd.get_prefix("/vlan/ip/"):
            if not meta.key:
                continue
            key = meta.key.decode("utf-8")
            raw = key.replace("/vlan/ip/", "", 1)        # may be '192.168.0.10' or '192.168.0.10/24'
            bare = normalize_ip(raw)
            if bare:
                etcd_used_bare.add(bare)

        # ---- Add Linode assigned VLAN IPs (bare) ----
        try:
            linode_assigned_bare = set(fetch_assigned_ips() or [])
        except LinodeScanIncomplete as e:
            # Fail closed: allocating from a partial view could duplicate an
            # IP already attached to an instance we couldn't read. 503 is
            # retried by 03-script-ip-allocate.sh.
            log("ERROR", f"Refusing to allocate - Linode VLAN-IP scan incomplete: {e}")
            return jsonify({"error": f"Linode VLAN-IP scan incomplete, retry later: {e}"}), 503
        used_bare = etcd_used_bare.union(linode_assigned_bare)

        # ---- Sync Linode IPs into etcd using canonical bare key (atomic-ish) ----
        for bare in (linode_assigned_bare - etcd_used_bare):
            key_bare = f"/vlan/ip/{bare}"
            payload = {
                "status": "allocated",
                "source": "linode-sync",
                "region": REGION,
                "subnet": str(ip_net),
                "allocated_at": datetime.utcnow().isoformat() + "Z",
                "linode_id": None,
                "notes": "Discovered via Linode API",
            }
            try:
                etcd.transaction(
                    compare=[etcd.transactions.version(key_bare) == 0],
                    success=[etcd.transactions.put(key_bare, yaml.safe_dump(payload))],
                    failure=[],
                )
                log("INFO", f"SYNC: Added Linode-assigned IP to etcd (bare key): {bare}")
            except Exception as e:
                log("WARN", f"Failed syncing {bare}: {str(e)}")

        # Recompute
        used_bare = used_bare.union(linode_assigned_bare)

        res = reserved_set(ip_net)
        log("DEBUG", f"Starting candidate scan: subnet={subnet}, reserved={len(res)}, used={len(used_bare)}")

        # Iterate usable hosts only (safe)
        candidates_tried = 0
        for host_ip in ip_net.hosts():
            bare = str(host_ip)

            if bare in res:
                log("DEBUG", f"Skipping reserved IP: {bare}")
                continue

            if bare in used_bare:
                log("DEBUG", f"Skipping already-used IP: {bare}")
                continue

            candidates_tried += 1

            # Canonical key (NEW)
            key_bare = f"/vlan/ip/{bare}"

            # Old key style (if your initializer still writes it): /vlan/ip/<ip>/<prefix>
            key_old_cidr = f"/vlan/ip/{bare}{cidr_suffix}"

            payload = {
                "status": "allocated",
                "source": "api-allocate",
                "region": REGION,
                "subnet": str(ip_net),
                "allocated_at": datetime.utcnow().isoformat() + "Z",
                "linode_id": None,
                "notes": "",
            }

            try:
                # Transaction: allocate ONLY if neither bare-key nor old-cidr-key exists
                ok, _ = etcd.transaction(
                    compare=[
                        etcd.transactions.version(key_bare) == 0,
                        etcd.transactions.version(key_old_cidr) == 0,
                    ],
                    success=[
                        etcd.transactions.put(key_bare, yaml.safe_dump(payload)),
                    ],
                    failure=[],
                )

                if ok:
                    allocated_cidr = f"{bare}{cidr_suffix}"
                    log("INFO", f"SUCCESS: Allocated IP: {allocated_cidr} (stored as bare key {key_bare})")
                    return jsonify({
                        "allocated_ip": allocated_cidr,   # backward compatible
                        "ip": bare,                       # useful for UI/logic
                        "cidr": cidr_suffix
                    }), 200
                else:
                    # Lost the CAS race - another concurrent /allocate request (this
                    # replica or one of the other 2) claimed this exact IP between our
                    # read of used_bare and this transaction. Not an error: correctness
                    # is guaranteed by the CAS itself, this is just the expected retry
                    # path under concurrent onboarding. Move on to the next candidate.
                    log("DEBUG", f"Lost allocation race for {bare} (already claimed by a concurrent request) - trying next candidate")

            except Exception as e:
                log("ERROR", f"etcd transaction failed for {bare}: {str(e)}")
                return jsonify({"error": f"Failed to allocate IP: {str(e)}"}), 500

        msg = f"No IPs available in subnet {subnet}. Tried={candidates_tried}, Used={len(used_bare)}, Reserved={len(res)}"
        log("ERROR", f"{msg}")
        return jsonify({"error": msg}), 400

    except Exception as e:
        log("ERROR", f"Unexpected error in /allocate endpoint: {str(e)}")
        return jsonify({"error": f"Unexpected error: {str(e)}"}), 500


# --------------------------------------------------------------------------------------
# POST /release
# -------------
# Input:
#   {"ip_address": "192.168.0.9"}  OR {"ip_address": "192.168.0.9/24"}
#
# Behavior:
# - Normalizes the IP to bare form
# - Prevents releasing reserved IPs
# - Deletes both possible key styles:
#      /vlan/ip/<bare>
#      /vlan/ip/<bare>/<cidr>
# - Returns 200 if any deletion happened, else 404
# --------------------------------------------------------------------------------------

@app.route("/release", methods=["POST"])
# --------------------------------------------------------------------------------------
# POST /release
# -------------
# Input:
#   {"ip_address": "192.168.0.9"}  OR {"ip_address": "192.168.0.9/24"}
#
# Behavior:
# - Normalizes the IP to bare form
# - Prevents releasing reserved IPs
# - Deletes both possible key styles:
#      /vlan/ip/<bare>
#      /vlan/ip/<bare>/<cidr>
# - Returns 200 if any deletion happened, else 404
# --------------------------------------------------------------------------------------

def release_ip():
    try:
        data = request.get_json(silent=True) or {}
        ip_address = data.get("ip_address")
        if not ip_address:
            return jsonify({"error": "IP address not provided"}), 400

        REGION = os.getenv("REGION")
        SUBNET = os.getenv("SUBNET")
        if not REGION or not SUBNET:
            return jsonify({"error": "Missing REGION or SUBNET env variable"}), 500

        try:
            ip_net = ipaddress.ip_network(SUBNET, strict=False)
            cidr_suffix = f"/{ip_net.prefixlen}"
        except Exception:
            return jsonify({"error": "Invalid SUBNET env variable"}), 500

        bare = normalize_ip(ip_address)

        if ip_allocator_mode() == "ipam":
            msg = (f"IP_ALLOCATOR=ipam: {bare} is managed by the external IPAM (freed there when its "
                   "Linode is deleted, or released in the IPAM directly) - nothing to release here.")
            log("WARN", msg)
            return jsonify({"error": msg}), 409

        # reserved protection
        if bare in reserved_set(ip_net):
            log("WARN", f"Attempted to release reserved IP: {bare}")
            return jsonify({"error": f"IP address {bare} is reserved and cannot be released."}), 403

        etcd = get_etcd_connection()

        key_bare = f"/vlan/ip/{bare}"
        key_old_cidr = f"/vlan/ip/{bare}{cidr_suffix}"

        deleted_any = False
        try:
            if etcd.delete(key_bare):
                deleted_any = True
            if etcd.delete(key_old_cidr):
                deleted_any = True
        except Exception as e:
            log("ERROR", f"Release failed: {str(e)}")
            return jsonify({"error": f"Release failed: {str(e)}"}), 500

        if deleted_any:
            log("INFO", f"Released IP from etcd: {bare} (deleted bare and/or old cidr key)")
            return jsonify({"status": "IP released", "ip": bare}), 200

        log("WARN", f"IP {bare} not found in etcd")
        return jsonify({"error": f"IP address {bare} not found in etcd"}), 404

    except Exception as e:
        log("ERROR", f"Unexpected error in /release endpoint: {str(e)}")
        return jsonify({"error": f"Unexpected error: {str(e)}"}), 500


# --------------------------------------------------------------------------------------
# GET /health
# -----------
# Purpose:
# - Used for readiness/liveness probes and general diagnostics.
#
# Checks:
# 1) Linode token readable
# 2) Linode API reachable (/account and /networking/ips)
# 3) etcd reachable (status)
# 4) local system health (CPU/mem)
# --------------------------------------------------------------------------------------

@app.route("/health", methods=["GET"])
# --------------------------------------------------------------------------------------
# GET /health
# -----------
# Purpose:
# - Used for readiness/liveness probes and general diagnostics.
#
# Checks:
# 1) Linode token readable
# 2) Linode API reachable (/account and /networking/ips)
# 3) etcd reachable (status)
# 4) local system health (CPU/mem)
# --------------------------------------------------------------------------------------

def health_check():
    try:
        linode_token = fetch_linode_token()
        if not linode_token:
            log("ERROR", "Health check: Failed to validate Linode CLI configuration")
            return jsonify({"status": "unhealthy", "error": "Invalid Linode CLI configuration"}), 500

        headers = {"Authorization": f"Bearer {linode_token}"}
        REGION = os.getenv("REGION")
        if not REGION:
            log("ERROR", "Health check: REGION environment variable not set")
            return jsonify({"status": "unhealthy", "error": "REGION environment variable not set"}), 500

        start_time = time.time()
        response = requests.get("https://api.linode.com/v4/account", headers=headers, timeout=8)
        latency_ms = (time.time() - start_time) * 1000

        if response.status_code == 401:
            return jsonify({"status": "unhealthy", "error": "Unauthorized access"}), 500
        if response.status_code != 200:
            return jsonify({"status": "unhealthy", "error": "Failed to connect to Linode API"}), 500

        response = requests.get("https://api.linode.com/v4/networking/ips", headers=headers, timeout=8)
        if response.status_code != 200:
            return jsonify({"status": "unhealthy", "error": "Failed to access networking API"}), 500

        # etcd
        etcd = get_etcd_connection()
        etcd.status()

        if not system_health_check():
            return jsonify({"status": "unhealthy", "error": "System health checks failed"}), 500

        return jsonify({"status": "healthy", "latency_ms": latency_ms}), 200

    except Exception as e:
        log("ERROR", f"Health check: {str(e)}")
        return jsonify({"status": "unhealthy", "error": str(e)}), 500


# --------------------------------------------------------------------------------------
# GET /api/v1/vlan-ips
# --------------------
# Returns the set of IPs currently recorded in etcd under ETCD_PREFIX (default /vlan/ip/).
# This endpoint is typically consumed by your future "VLAN IP inventory dashboard".
#
# Note:
# - We normalize keys to bare IP so historical key formats do not create duplicates in UI.
# --------------------------------------------------------------------------------------

@app.get("/api/v1/vlan-ips")
# --------------------------------------------------------------------------------------
# GET /api/v1/vlan-ips
# --------------------
# Returns the set of IPs currently recorded in etcd under ETCD_PREFIX (default /vlan/ip/).
# This endpoint is typically consumed by your future "VLAN IP inventory dashboard".
#
# Note:
# - We normalize keys to bare IP so historical key formats do not create duplicates in UI.
# --------------------------------------------------------------------------------------

def list_ips():
    prefix = os.getenv("ETCD_PREFIX", "/vlan/ip/")
    ips = []
    etcd = get_etcd()

    for _value, meta in etcd.get_prefix(prefix):
        key = meta.key.decode()
        raw = key.split(prefix, 1)[1]
        bare = normalize_ip(raw)
        if bare:
            ips.append(bare)

    ips = sorted(set(ips), key=lambda s: [int(x) for x in s.split(".")])
    return jsonify({"ips": ips})


# --------------------------------------------------------------------------------------
# POST /api/v1/refresh
# --------------------
# Creates a new run of the VLAN IP initializer job inside Kubernetes to re-sync etcd
# with current Linode allocations.
#
# Safety:
# - We generate a unique job name using UUID suffix so multiple refresh requests do not
#   clash. (You will still want server-side rate limiting/capping to avoid spam.)
# --------------------------------------------------------------------------------------

@app.post("/api/v1/refresh")
# --------------------------------------------------------------------------------------
# POST /api/v1/refresh
# --------------------
# Creates a new run of the VLAN IP initializer job inside Kubernetes to re-sync etcd
# with current Linode allocations.
#
# Safety:
# - We generate a unique job name using UUID suffix so multiple refresh requests do not
#   clash. (You will still want server-side rate limiting/capping to avoid spam.)
# --------------------------------------------------------------------------------------

def refresh():
    ns = os.getenv("NAMESPACE", "kube-system")
    manifest_path = "/manifests/05-vlan-ip-initializer-job.yaml"

    with open(manifest_path, "r") as f:
        job_def = yaml.safe_load(f)

    base_name = job_def["metadata"]["name"]
    run_name = f"{base_name}-{uuid.uuid4().hex[:6]}"
    job_def["metadata"]["name"] = run_name
    job_def["metadata"]["namespace"] = ns

    batch, _ = k8s_api()
    batch.create_namespaced_job(namespace=ns, body=job_def)
    return jsonify({"jobName": run_name})


# --------------------------------------------------------------------------------------
# GET /api/v1/refresh/<job_name>/detail
# ------------------------------------
# Provides:
# - Job status (Running/Succeeded/Failed)
# - start/completion timestamps (if available)
# - best-effort pod logs (tail)
#
# This is meant to power the UI "Refresh status" view.
# --------------------------------------------------------------------------------------

@app.get("/api/v1/refresh/<job_name>/detail")
# --------------------------------------------------------------------------------------
# GET /api/v1/refresh/<job_name>/detail
# ------------------------------------
# Provides:
# - Job status (Running/Succeeded/Failed)
# - start/completion timestamps (if available)
# - best-effort pod logs (tail)
#
# This is meant to power the UI "Refresh status" view.
# --------------------------------------------------------------------------------------

def refresh_detail(job_name):
    ns = os.getenv("NAMESPACE", "kube-system")
    batch, core = k8s_api()
    job = batch.read_namespaced_job_status(job_name, ns)

    status = "Running"
    started_at = job.status.start_time.isoformat() if job.status.start_time else None
    completed_at = None

    if job.status.completion_time:
        completed_at = job.status.completion_time.isoformat()
        status = "Succeeded"

    for c in (job.status.conditions or []):
        if c.type == "Failed" and c.status == "True":
            status = "Failed"
            if not completed_at and c.last_transition_time:
                completed_at = c.last_transition_time.isoformat()

    # best-effort pod logs
    pod_name, logs = None, ""
    pods = core.list_namespaced_pod(ns)
    for p in pods.items:
        if p.metadata and p.metadata.name and job_name in p.metadata.name:
            pod_name = p.metadata.name
            try:
                logs = core.read_namespaced_pod_log(name=pod_name, namespace=ns, tail_lines=500)
            except Exception:
                pass
            break

    return jsonify({
        "status": status,
        "startedAt": started_at,
        "completedAt": completed_at,
        "podName": pod_name,
        "logs": logs,
    })


if __name__ == "__main__":
    validate_environment()
    ipam_startup_check()
    log("INFO", f"Starting vlan-ip-controller on 0.0.0.0:8080 (log_level={os.getenv('LOG_LEVEL', 'INFO').strip().upper()})")
    # threaded=True: without this, Werkzeug's dev server handles one request
    # at a time. /allocate can legitimately block for 1-3+ minutes on a cold
    # cache (a full serial scan of every Linode instance in the region - see
    # TROUBLESHOOTING.md entry 6), which was starving concurrent /health
    # probe requests on the same single-threaded process and causing kubelet
    # to kill the pod on repeated liveness/readiness failures. Safe to run
    # concurrently: the actual duplicate-IP guard is an atomic etcd
    # compare-and-swap transaction in allocate_ip() (see /allocate above),
    # not anything that depends on requests being serialized - that
    # transaction already has to be race-safe across this app's 3 separate
    # replicas today, which share no memory at all, so one more thread
    # within a single process doesn't introduce anything etcd wasn't
    # already arbitrating.
    app.run(host="0.0.0.0", port=8080, debug=False, threaded=True)
