#!/bin/bash
# 11-vlan-ip-reconciler.sh
#
# Periodically reconciles etcd's "used VLAN IP" tracking against Linode's own
# real, current VLAN interface attachments, and releases any IP etcd thinks
# is used that Linode confirms nothing actually holds anymore.
#
# Why this exists
# ----------------
# Deleting or recycling a node (manually, via a crash, or via the cluster
# autoscaler) never releases the VLAN IP that node was allocated - nothing
# in vlan-manager/vlan-config-controller calls /release on node teardown.
# Every such event leaves a permanent orphan entry in etcd. Left unchecked,
# this silently shrinks the allocatable pool until it's fully exhausted -
# which is exactly what happened in production: a /24 SUBNET with only 4
# real attachments had all 254 usable addresses marked "used" in etcd,
# stalling every new node's VLAN attach indefinitely.
#
# Safety design (read before changing MIN_CONFIRM_AGE_SECONDS or the cap)
# -------------------------------------------------------------------------
# - An IP allocated to a node that has been shut down for its own config
#   update, but hasn't had that config-update applied by
#   vlan-config-controller yet, will correctly show as "used" in etcd while
#   NOT yet appearing in a live Linode scan (Linode's interfaces haven't
#   been updated yet). Treating that as orphaned and releasing it mid-cycle
#   would risk a duplicate IP allocation. To avoid this:
#     1) Any IP tied to a pending/processing job in /vlan-config/ is always
#        excluded from consideration, regardless of what the Linode scan
#        shows.
#     2) An IP must be seen as an orphan candidate across two separate runs,
#        at least MIN_CONFIRM_AGE_SECONDS apart, before it is actually
#        released. First sighting only records a candidate timestamp in
#        etcd; nothing is released on first sighting.
# - MAX_AUTO_RELEASE_PER_RUN caps how many IPs this script will release
#   automatically in a single pass. If confirmed orphans exceed that count,
#   none of them are auto-released and a loud log line is emitted instead -
#   releasing an unusually large batch at once is far more likely to mean a
#   bug in this script's own scan than a normal amount of node churn, and
#   auto-releasing through that blindly would make the failure mode worse,
#   not better.
# - This script only ever touches IPs inside the currently-configured
#   SUBNET. Older/unrelated ranges left over from a previous SUBNET value
#   are deliberately left alone - reconciling those is a separate, manual
#   decision, not something to automate blindly.
#
# -----------------------------------------------------
# Author:
# - Sandip Gangdhar
# - GitHub: https://github.com/sandipgangdhar
#
# © Linode-LKE-Private-Network | Developed by Sandip Gangdhar | 2025

set -uo pipefail

# LOG_LEVEL (env, default INFO) gates verbosity: DEBUG < INFO < WARN < ERROR.
log() {
  local level="$1"; shift
  local configured="${LOG_LEVEL:-INFO}"
  local rank threshold
  case "$level" in
    DEBUG) rank=0 ;;
    WARN)  rank=2 ;;
    ERROR) rank=3 ;;
    *)     rank=1 ;;  # INFO and any unrecognized level
  esac
  case "$configured" in
    DEBUG) threshold=0 ;;
    WARN)  threshold=2 ;;
    ERROR) threshold=3 ;;
    *)     threshold=1 ;;
  esac
  (( rank < threshold )) && return 0
  echo "[RECONCILER] [$level] $(date '+%Y-%m-%d %H:%M:%S') $*"
}

: "${ETCD_ENDPOINTS:?ETCD_ENDPOINTS not set}"
: "${REGION:?REGION not set}"
: "${SUBNET:?SUBNET not set}"
: "${LINODE_API_KEY:?LINODE_API_KEY not set}"

VLAN_IP_API="${VLAN_IP_API:-http://vlan-ip-controller-service.kube-system.svc.cluster.local:8080}"
MIN_CONFIRM_AGE_SECONDS="${MIN_CONFIRM_AGE_SECONDS:-900}"    # 15 minutes
MAX_AUTO_RELEASE_PER_RUN="${MAX_AUTO_RELEASE_PER_RUN:-20}"
CANDIDATE_PREFIX="/vlan-ip-reconciler/candidate/"
JOB_PREFIX="/vlan-config/"

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

get_healthy_etcd() {
  IFS=',' read -ra EPS <<< "$ETCD_ENDPOINTS"
  for ep in "${EPS[@]}"; do
    if curl -fsS --max-time 2 "$ep/health" >/dev/null 2>&1; then
      echo "$ep"
      return 0
    fi
  done
  return 1
}

ip_in_subnet() {
  python3 -c "
import ipaddress, sys
try:
    ip = ipaddress.ip_address(sys.argv[1])
    net = ipaddress.ip_network(sys.argv[2], strict=False)
    sys.exit(0 if ip in net else 1)
except Exception:
    sys.exit(2)
" "$1" "$2" 2>/dev/null
}

# Mirrors reserved_set() in scripts/06-rest-api.py exactly (network address,
# broadcast address, first usable host) - those three are permanently
# marked "used" in etcd by 05-script-ip-list-initialize.sh so they can never
# be handed out by /allocate, but they never show up in a real Linode VLAN
# scan either (nothing is ever actually attached at those addresses). Without
# this check they show up as "orphan candidates" every single run forever -
# /release's own reserved-address guard stops them from ever actually being
# released, so this was never a correctness bug, just permanent log noise
# and wasted release attempts on every confirmed-candidate run. Confirmed
# live: reconciling a real cluster's SUBNET reported its network/gateway/
# broadcast addresses as confirmed orphans and attempted (and was correctly
# refused) to release all three, every time.
ip_is_reserved() {
  python3 -c "
import ipaddress, sys
try:
    ip = ipaddress.ip_address(sys.argv[1])
    net = ipaddress.ip_network(sys.argv[2], strict=False)
    reserved = {net.network_address, net.broadcast_address}
    gw = sys.argv[3] if len(sys.argv) > 3 else ''
    if gw:
        reserved.add(ipaddress.ip_address(gw.split('/')[0]))
    else:
        hosts = list(net.hosts())
        if hosts:
            reserved.add(hosts[0])
    sys.exit(0 if ip in reserved else 1)
except Exception:
    sys.exit(2)
" "$1" "$2" "${VLAN_GATEWAY_IP:-}" 2>/dev/null
}

# ------------------------------------------------------------
# Linode-side scan: every VLAN IP actually attached to an instance in
# $REGION, across BOTH interface generations (see the long comment in
# 02-script-vlan-attach.sh):
#   - legacy_config: config profiles' interfaces[] (purpose == "vlan")
#   - linode:        /linode/instances/{id}/interfaces (.vlan.ipam_address);
#                    their config profiles report "interfaces": null.
#
# FAIL-SAFE CONTRACT: prints bare IPs (one per line) and returns 0 ONLY if
# every API call succeeded. Any failure returns 1 and the caller must not
# release anything this run. A missed attachment here = an in-use IP
# "confirmed orphaned" and handed to a second node (duplicate IP). That is
# exactly what the old scan did on Linode-Interfaces nodes (it read only
# config profiles, so every such node's IP looked orphaned), and also on
# accounts with >100 Linodes (no --all-rows) or on any swallowed API error.
# ------------------------------------------------------------
LINODE_IFACES_JQ_NORMALIZE='def norm_linode_ifaces:
  (if type == "array" then
     [ .[] | if (type == "object" and has("interfaces")) then (.interfaces | if type == "array" then .[] else . end) else . end ]
   elif (type == "object" and has("interfaces")) then (.interfaces // [])
   else [] end)
  | map(select(type == "object"))
  | map(
      if .vlan != null then {purpose: "vlan", id: .id, label: .vlan.vlan_label, ipam_address: .vlan.ipam_address}
      elif .vpc != null then {purpose: "vpc", id: .id, subnet_id: .vpc.subnet_id}
      elif .public != null then {purpose: "public", id: .id}
      else empty end);'

# Direct Linode API call (curl). Used for everything Linode-Interfaces
# related instead of linode-cli, whose --json output is filtered through
# its bundled API model: fields it doesn't know about (or chooses to hide,
# e.g. vpc.subnet_id - confirmed live) are silently dropped, and the CLI
# version inside the image is not pinned. A silently-missing
# interface_generation or vlan.ipam_address would be read as "legacy" /
# "no VLAN" - exactly the misreads that lead to duplicate IPs.
# Usage: linode_api METHOD /path [json-body]. Prints the response body;
# returns 0 only for an HTTP 2xx.
LINODE_API_BASE="${LINODE_API_BASE:-https://api.linode.com/v4}"
linode_api() {
  local method="$1" path="$2" body="${3:-}" out code
  local -a args=(-sS --max-time 30 -X "$method"
    -H "Authorization: Bearer ${LINODE_API_KEY}"
    -H "Content-Type: application/json"
    -w $'\n%{http_code}')
  [[ -n "$body" ]] && args+=(-d "$body")
  out="$(curl "${args[@]}" "${LINODE_API_BASE}${path}" 2>/dev/null)" || return 1
  code="${out##*$'\n'}"
  printf '%s' "${out%$'\n'*}"
  [[ "$code" =~ ^2[0-9][0-9]$ ]]
}

# Output: one "ip<TAB>vlan_label<TAB>linode_id" line per VLAN attachment.
scan_linode_vlan_ips() {
  local list='[]' page=1 pages=1 resp id gen raw cfgs
  # Raw API (not linode-cli) so interface_generation can never be silently
  # filtered out - see linode_api(). Every page must succeed.
  while (( page <= pages )); do
    resp="$(linode_api GET "/linode/instances?page=${page}&page_size=500")" || return 1
    jq -e '(.data | type) == "array"' <<<"$resp" >/dev/null 2>&1 || return 1
    pages="$(jq -r '.pages // 1' <<<"$resp")"
    [[ "$pages" =~ ^[0-9]+$ ]] || return 1
    list="$(jq -c --argjson acc "$list" '$acc + .data' <<<"$resp")"
    page=$((page + 1))
  done

  while IFS=$'\t' read -r id gen; do
    [[ -z "$id" ]] && continue
    if [[ "$gen" == "linode" ]]; then
      raw="$(linode_api GET "/linode/instances/${id}/interfaces")" || return 1
      jq -er --arg id "$id" "${LINODE_IFACES_JQ_NORMALIZE} norm_linode_ifaces | map(select(.purpose == \"vlan\" and .ipam_address != null)) | .[] | [(.ipam_address | split(\"/\")[0]), (.label // \"\"), \$id] | @tsv" <<<"$raw" 2>/dev/null
      # jq -e with zero output exits 4 - only a real parse failure (>1, !=4) is an error
      [[ "${PIPESTATUS[0]}" -eq 0 || "${PIPESTATUS[0]}" -eq 4 ]] || return 1
    else
      # The raw /configs listing includes each profile's interfaces[].
      cfgs="$(linode_api GET "/linode/instances/${id}/configs?page_size=500")" || return 1
      jq -e '(.data | type) == "array"' <<<"$cfgs" >/dev/null 2>&1 || return 1
      jq -r --arg id "$id" '[.data[] | (.interfaces // [])[]? | select(.purpose == "vlan" and .ipam_address != null) | [(.ipam_address | split("/")[0]), (.label // ""), $id]] | unique | .[] | @tsv' <<<"$cfgs"
    fi
  done < <(jq -r --arg region "$REGION" '.[] | select(.region == $region) | [(.id|tostring), (.interface_generation // "legacy_config")] | @tsv' <<<"$list")
  return 0
}

# ------------------------------------------------------------
# Report VLAN IPs attached to more than one Linode on the same VLAN label
# (input: scan_linode_vlan_ips output). Read-only: logs an ERROR per
# duplicate plus a summary line; changes nothing. The usual cause is two clusters
# sharing a VLAN with overlapping SUBNET ranges onboarding nodes at the same
# time: each cluster's etcd only knows its own allocations, and the Linode
# scan cannot see the other cluster's IP until its interface is attached
# (1-3 min after allocation). Found live: two LKE Standard clusters deployed
# together on one VLAN got the same three IPs. Fix: give every cluster on a
# shared VLAN a disjoint SUBNET (VLAN_CIDR keeps the full prefix) -
# docs/TROUBLESHOOTING.md #33.
# ------------------------------------------------------------
report_duplicate_vlan_ips() {
  local scan="$1" line n=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    log ERROR "Duplicate VLAN IP: $line. Two nodes answer for the same address, so traffic to it is unreliable. Clusters sharing a VLAN need disjoint SUBNET ranges - see docs/TROUBLESHOOTING.md #33."
    n=$((n + 1))
  done < <(printf '%s\n' "$scan" | LC_ALL=C awk -F'\t' 'NF>=3 && $1!="" {k=$2"\t"$1; if (!seen[k SUBSEP $3]++) {c[k]++; ids[k]=ids[k] (ids[k]?",":"") $3}} END {for (k in c) if (c[k]>1) {split(k,a,"\t"); printf "%s on VLAN %s (linodes %s)\n", a[2], a[1], ids[k]}}' | sort)
  if (( n > 0 )); then
    log ERROR "$n duplicate VLAN IP(s) found in ${REGION:-this region}."
  fi
  return 0
}

# ------------------------------------------------------------
# Test seam: lets tests/bash `source` this script and call its functions
# directly (e.g. ip_in_subnet, get_healthy_etcd) without running the main
# reconciliation pass below, which talks to the real etcd/Linode APIs.
# Unset in every real deployment - the CronJob always execs this script
# directly, never sources it - so this is a no-op there. See
# tests/README.md.
# ------------------------------------------------------------
if [[ "${SOURCE_ONLY_FOR_TESTS:-false}" == "true" ]]; then
  return 0 2>/dev/null || exit 0
fi

EP="$(get_healthy_etcd)"
if [[ -z "$EP" ]]; then
  log ERROR "No healthy etcd endpoint reachable. Exiting without making any changes."
  exit 1
fi

log INFO "Starting VLAN IP reconciliation pass (REGION=$REGION, SUBNET=$SUBNET)"

# ------------------------------------------------------------
# 1) etcd's view of "used" IPs, scoped to the current SUBNET only.
# ------------------------------------------------------------
ETCD_USED_JSON=$(curl -s --max-time 30 "$VLAN_IP_API/api/v1/vlan-ips")
if [[ -z "$ETCD_USED_JSON" ]]; then
  log ERROR "Failed to reach vlan-ip-controller's /api/v1/vlan-ips. Exiting without making any changes."
  exit 1
fi

ALL_ETCD_USED_IPS=()
while IFS= read -r ip; do
  [[ -n "$ip" ]] && ALL_ETCD_USED_IPS+=("$ip")
done < <(echo "$ETCD_USED_JSON" | jq -r '.ips[]?' 2>/dev/null | sort -u)

ETCD_USED_IPS=()
if (( ${#ALL_ETCD_USED_IPS[@]} > 0 )); then
  for ip in "${ALL_ETCD_USED_IPS[@]}"; do
    if ip_in_subnet "$ip" "$SUBNET" && ! ip_is_reserved "$ip" "$SUBNET"; then
      ETCD_USED_IPS+=("$ip")
    fi
  done
fi
log INFO "etcd tracks ${#ALL_ETCD_USED_IPS[@]} IP(s) as used in total; ${#ETCD_USED_IPS[@]} of those fall inside the current SUBNET ($SUBNET) and are reconcilable (excludes the network/gateway/broadcast addresses, which stay permanently \"used\" by design - see ip_is_reserved())."

# ------------------------------------------------------------
# 2) Linode's real ground truth for this region (same logic
#    vlan-ip-controller's own fetch_assigned_ips() uses server-side).
# ------------------------------------------------------------
log INFO "Scanning Linode account (region=$REGION) for real VLAN attachments - this can take a while on larger accounts..."
LINODE_REAL_IPS=()
if ! SCAN_OUT="$(scan_linode_vlan_ips)"; then
  log ERROR "Linode VLAN-attachment scan failed or was incomplete. Exiting WITHOUT recording candidates or releasing anything (a partial scan would make in-use IPs look orphaned)."
  exit 1
fi
while IFS= read -r ip; do
  [[ -n "$ip" ]] && LINODE_REAL_IPS+=("$ip")
done < <(printf '%s\n' "$SCAN_OUT" | cut -f1 | sort -u)
log INFO "Linode reports ${#LINODE_REAL_IPS[@]} real VLAN attachment(s) in $REGION."
report_duplicate_vlan_ips "$SCAN_OUT"

# IP_ALLOCATOR=ipam: the external IPAM owns allocation and normally frees a node's
# claim itself when Linode reports the node's deletion. Nothing in etcd to reconcile
# here; instead ask vlan-ip-controller for its release backstop: claims made by THIS
# cluster whose Linode is definitely gone (404) on two runs >= MIN_CONFIRM_AGE_SECONDS
# apart are released in the IPAM, capped at MAX_AUTO_RELEASE_PER_RUN.
if [[ "${IP_ALLOCATOR:-etcd}" == "ipam" ]]; then
  log INFO "IP_ALLOCATOR=ipam: asking vlan-ip-controller to release claims of this cluster's deleted Linodes (backstop for the IPAM's own release)."
  RESP="$(curl -sS --max-time 600 -w $'\n%{http_code}' -X POST "$VLAN_IP_API/api/v1/ipam/reconcile" \
    -H "Content-Type: application/json" \
    -d "{\"min_confirm_age_seconds\": ${MIN_CONFIRM_AGE_SECONDS}, \"max_release\": ${MAX_AUTO_RELEASE_PER_RUN}}" 2>&1)" || true
  CODE="${RESP##*$'\n'}"
  BODY="${RESP%$'\n'*}"
  if [[ "$CODE" != "200" ]]; then
    log ERROR "IPAM release backstop failed (HTTP ${CODE:-none}): $BODY"
    exit 1
  fi
  log INFO "IPAM release backstop: $(echo "$BODY" | jq -c '{claims, present, unknown: (.unknown|length), candidates: [.candidates[]? | "\(.address) \(.age)s"], released: [.released[]?.address], release_failed, capped}' 2>/dev/null || echo "$BODY")"
  log INFO "Reconciliation pass complete."
  exit 0
fi

# ------------------------------------------------------------
# 3) IPs tied to an in-flight (pending/processing) job right now - never
#    treated as orphaned, regardless of what the Linode scan shows.
# ------------------------------------------------------------
JOBS_JSON=$(curl -s -X POST "$EP/v3/kv/range" \
  -H "Content-Type: application/json" \
  -d "{\"key\":\"$(b64 "$JOB_PREFIX")\",\"range_end\":\"$(b64 "/vlan-config0")\"}")

if ! echo "$JOBS_JSON" | jq -e 'has("header")' >/dev/null 2>&1; then
  log ERROR "Could not read in-flight /vlan-config jobs from etcd. Exiting without making any changes."
  exit 1
fi

IN_FLIGHT_IPS=()
while IFS= read -r v64; do
  [[ -z "$v64" ]] && continue
  decoded="$(echo "$v64" | base64 -d 2>/dev/null)"
  [[ -z "$decoded" ]] && continue
  status="$(echo "$decoded" | jq -r '.status // empty' 2>/dev/null)"
  [[ "$status" != "pending" && "$status" != "processing" ]] && continue
  while IFS= read -r ip; do
    [[ -n "$ip" ]] && IN_FLIGHT_IPS+=("$ip")
  done < <(echo "$decoded" | jq -r '((.interfaces // [])[]? | select(.purpose=="vlan") | .ipam_address), ((.add_interfaces // [])[]? | .vlan.ipam_address? // empty) | select(. != null)' 2>/dev/null | cut -d'/' -f1)
done < <(echo "$JOBS_JSON" | jq -r '.kvs[]?.value // empty' 2>/dev/null)

log INFO "${#IN_FLIGHT_IPS[@]} IP(s) tied to an in-flight job - excluded from consideration this run."

# ------------------------------------------------------------
# 4) Compute this run's orphan candidates.
# ------------------------------------------------------------
declare -A LINODE_REAL_SET IN_FLIGHT_SET
if (( ${#LINODE_REAL_IPS[@]} > 0 )); then
  for ip in "${LINODE_REAL_IPS[@]}"; do LINODE_REAL_SET["$ip"]=1; done
fi
if (( ${#IN_FLIGHT_IPS[@]} > 0 )); then
  for ip in "${IN_FLIGHT_IPS[@]}"; do IN_FLIGHT_SET["$ip"]=1; done
fi

CANDIDATES=()
if (( ${#ETCD_USED_IPS[@]} > 0 )); then
  for ip in "${ETCD_USED_IPS[@]}"; do
    if [[ -z "${LINODE_REAL_SET[$ip]:-}" && -z "${IN_FLIGHT_SET[$ip]:-}" ]]; then
      CANDIDATES+=("$ip")
    fi
  done
fi
log INFO "${#CANDIDATES[@]} orphan candidate(s) this run (before age-confirmation check)."

# Sanity guard: etcd tracks reconcilable IPs but Linode reports NO VLAN
# attachment at all in the region. Far more likely a scan/visibility
# problem (wrong token scope, new interface model, API change) than every
# node vanishing at once - and the cost asymmetry is total: leaving IPs
# allocated is harmless, releasing in-use ones is an outage. Do nothing.
if (( ${#LINODE_REAL_IPS[@]} == 0 && ${#CANDIDATES[@]} > 0 )); then
  log WARN "Linode reports zero VLAN attachments in $REGION while etcd tracks ${#ETCD_USED_IPS[@]} reconcilable IP(s). Refusing to treat any of them as orphaned this run - investigate (see docs/TROUBLESHOOTING.md)."
  log INFO "Reconciliation pass complete (no action)."
  exit 0
fi

# ------------------------------------------------------------
# 5) Age-gate: an IP must have been seen as a candidate on a previous run,
#    at least MIN_CONFIRM_AGE_SECONDS ago, before we actually release it.
#    First sighting only records the timestamp.
# ------------------------------------------------------------
NOW_EPOCH=$(date +%s)
CONFIRMED_RELEASES=()
declare -A STILL_CANDIDATE

if (( ${#CANDIDATES[@]} > 0 )); then
  for ip in "${CANDIDATES[@]}"; do
    STILL_CANDIDATE["$ip"]=1
    CAND_KEY="${CANDIDATE_PREFIX}${ip}"
    CAND_KEY_B64="$(b64 "$CAND_KEY")"

    EXISTING_B64=$(curl -s -X POST "$EP/v3/kv/range" \
      -H "Content-Type: application/json" \
      -d "{\"key\":\"$CAND_KEY_B64\"}" | jq -r '.kvs[0].value // empty')

    if [[ -z "$EXISTING_B64" ]]; then
      curl -s -X POST "$EP/v3/kv/put" -H "Content-Type: application/json" \
        -d "{\"key\":\"$CAND_KEY_B64\",\"value\":\"$(b64 "$NOW_EPOCH")\"}" >/dev/null
      log INFO "First sighting of $ip as orphaned - will re-check on a future run before releasing."
      continue
    fi

    FIRST_SEEN="$(echo "$EXISTING_B64" | base64 -d 2>/dev/null)"
    [[ "$FIRST_SEEN" =~ ^[0-9]+$ ]] || FIRST_SEEN="$NOW_EPOCH"
    AGE=$(( NOW_EPOCH - FIRST_SEEN ))

    if (( AGE >= MIN_CONFIRM_AGE_SECONDS )); then
      CONFIRMED_RELEASES+=("$ip")
    else
      log INFO "$ip still within confirmation window (${AGE}s / ${MIN_CONFIRM_AGE_SECONDS}s) - not releasing yet."
    fi
  done
fi

# Self-heal: prune candidate-tracking keys for IPs no longer seen as
# orphaned this run (e.g. a false positive earlier, or the IP legitimately
# came back into use).
EXISTING_CANDIDATES_JSON=$(curl -s -X POST "$EP/v3/kv/range" \
  -H "Content-Type: application/json" \
  -d "{\"key\":\"$(b64 "$CANDIDATE_PREFIX")\",\"range_end\":\"$(b64 "/vlan-ip-reconciler/candidate0")\"}")

while IFS= read -r k64; do
  [[ -z "$k64" ]] && continue
  full_key="$(echo "$k64" | base64 -d 2>/dev/null)"
  ip="${full_key#"$CANDIDATE_PREFIX"}"
  if [[ -z "${STILL_CANDIDATE[$ip]:-}" ]]; then
    curl -s -X POST "$EP/v3/kv/deleterange" -H "Content-Type: application/json" \
      -d "{\"key\":\"$(b64 "$full_key")\"}" >/dev/null
    log INFO "$ip is no longer orphaned - cleared its candidate tracking key."
  fi
done < <(echo "$EXISTING_CANDIDATES_JSON" | jq -r '.kvs[]?.key // empty' 2>/dev/null)

# ------------------------------------------------------------
# 6) Release confirmed orphans, unless this run's count is above the
#    safety cap.
# ------------------------------------------------------------
if (( ${#CONFIRMED_RELEASES[@]} == 0 )); then
  log INFO "Nothing confirmed for release this run."
elif (( ${#CONFIRMED_RELEASES[@]} > MAX_AUTO_RELEASE_PER_RUN )); then
  log WARN "${#CONFIRMED_RELEASES[@]} IP(s) are confirmed orphaned this run - above the safety cap of $MAX_AUTO_RELEASE_PER_RUN. NOT auto-releasing any of them. This many at once is unusual and more likely means a scan/config problem than normal node churn - investigate manually before releasing (see docs/TROUBLESHOOTING.md)."
else
  for ip in "${CONFIRMED_RELEASES[@]}"; do
    log INFO "Releasing confirmed orphaned IP: $ip"
    RESP=$(curl -s -X POST "$VLAN_IP_API/release" \
      -H "Content-Type: application/json" \
      -d "{\"ip_address\": \"$ip\"}")
    log INFO "-> $RESP"
    curl -s -X POST "$EP/v3/kv/deleterange" -H "Content-Type: application/json" \
      -d "{\"key\":\"$(b64 "${CANDIDATE_PREFIX}${ip}")\"}" >/dev/null
  done
fi

log INFO "Reconciliation pass complete."
