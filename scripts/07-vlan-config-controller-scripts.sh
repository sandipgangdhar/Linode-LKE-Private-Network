#!/bin/bash
# NOTE: intentionally NOT using `set -e` here (only -u and pipefail).
# Previously this script used `set -euo pipefail`, and the main loop piped
# job results into a `while read` loop (`... | while read; do process_job;
# done`), which bash runs in a subshell. Any single unguarded command inside
# process_job() returning non-zero (a transient linode-cli/curl failure) let
# `set -e` kill that subshell, which - via pipefail - propagated up and
# killed the entire script. The container then restarted, but the code path
# that released the leader lock never ran, permanently wedging the lock with
# no replica ever able to acquire it again (see the lease-based lock below,
# which is the real fix for that specific consequence). A long-running
# daemon loop that must survive a single bad job's failure is fundamentally
# a bad fit for `errexit` semantics - explicit checks (already used
# throughout this file) are safer here than relying on `set -e`.
set -uo pipefail

# ============================================================
# vlan-config-controller (replicas-safe, replicas >= 2)
#
# Jobs:  /vlan-config/<LINODE_ID> -> base64(JSON)
# Leader lock: /vlan-config-controller/leader -> value=<POD_NAME>, bound to
#   an etcd lease with periodic keepalive. If the holder dies for any reason
#   (crash, OOM-kill, eviction, node failure) without explicitly releasing
#   the lock, the lease simply expires within LOCK_LEASE_TTL seconds and
#   another replica can take over - the lock can no longer be stuck forever.
#
# One controller pod wins the leader lock and processes pending jobs.
# ============================================================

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
  echo "[CONTROLLER] [$level] $(date '+%Y-%m-%d %H:%M:%S') $*"
}

: "${ETCD_ENDPOINTS:?ETCD_ENDPOINTS not set}"
: "${LINODE_API_KEY:?LINODE_API_KEY not set}"

POD_NAME="${POD_NAME:-${HOSTNAME:-unknown}}"
LOCK_KEY="/vlan-config-controller/leader"
PREFIX="/vlan-config/"

# JOB_WAIT_TIMEOUT_SECONDS: how long process_job() will wait for Linode to
# report "offline" (after shutdown) or "running" (after boot) before giving
# up on that specific job. Without this, a single wedged instance (e.g.
# stuck in "shutting_down" - see docs/TROUBLESHOOTING.md) waits forever,
# and - combined with serial processing - stalls every other node queued
# behind it too. On timeout the job is marked status=failed (with a
# failure_reason and failed_at timestamp) and left alone; it is NOT
# auto-retried by this controller. In practice it still gets retried:
# the vlan-manager DaemonSet pod on that node re-submits a fresh "pending"
# job every time its container restarts and finds VLAN still not attached
# (configure_interfaces() unconditionally overwrites the job), so a
# transient failure heals itself via the pod's own restart loop. A job
# that keeps failing points at a genuinely wedged Linode instance needing
# manual investigation, not a bug in this timeout.
JOB_WAIT_TIMEOUT_SECONDS="${JOB_WAIT_TIMEOUT_SECONDS:-300}"

# MAX_CONCURRENT_JOBS: how many pending jobs this leader replica processes
# at once, instead of one at a time. Different Linode instances are
# independent of each other from Linode's API's point of view, and the
# etcd compare-and-swap on each job's pending->processing transition
# already makes concurrent claims safe - the old one-at-a-time loop was a
# control-loop limitation, not a correctness requirement. Keeping this
# bounded (rather than unlimited) avoids firing off a burst of concurrent
# shutdown/status-poll/boot cycles large enough to risk Linode API rate
# limiting during a large simultaneous scale-up.
MAX_CONCURRENT_JOBS="${MAX_CONCURRENT_JOBS:-5}"

LOCK_LEASE_TTL=30            # seconds; lock auto-expires if holder stops renewing
LOCK_KEEPALIVE_INTERVAL=10   # renew well before TTL expiry
LOCK_LEASE_ID=""
LOCK_KEEPALIVE_PID=""

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

# ------------------------------------------------------------
# Select healthy etcd endpoint dynamically
# ------------------------------------------------------------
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

# ------------------------------------------------------------
# Lease helpers (back the leader lock with a TTL so a dead holder can never
# wedge it forever)
# ------------------------------------------------------------
grant_lease() {
  local EP="$1"
  local RESP
  RESP=$(curl -s -X POST "$EP/v3/lease/grant" \
    -H "Content-Type: application/json" \
    -d "{\"TTL\": $LOCK_LEASE_TTL}")
  echo "$RESP" | jq -r '.ID // empty'
}

revoke_lease() {
  local EP="$1"
  local LEASE_ID="$2"
  [[ -z "$LEASE_ID" ]] && return 0
  curl -s -X POST "$EP/v3/lease/revoke" \
    -H "Content-Type: application/json" \
    -d "{\"ID\": \"$LEASE_ID\"}" >/dev/null 2>&1 || true
}

keepalive_lease() {
  local EP="$1"
  local LEASE_ID="$2"
  while true; do
    sleep "$LOCK_KEEPALIVE_INTERVAL"
    curl -s -X POST "$EP/v3/lease/keepalive" \
      -H "Content-Type: application/json" \
      -d "{\"ID\": \"$LEASE_ID\"}" >/dev/null 2>&1 || true
  done
}

# ------------------------------------------------------------
# Acquire leader lock (multi-replica safe, lease-backed)
# ------------------------------------------------------------
acquire_lock() {
  local EP="$1"
  local RESPONSE

  LOCK_LEASE_ID="$(grant_lease "$EP")"
  if [[ -z "$LOCK_LEASE_ID" || "$LOCK_LEASE_ID" == "null" ]]; then
    log WARN "Failed to grant etcd lease for leader lock."
    LOCK_LEASE_ID=""
    return 1
  fi

  RESPONSE=$(curl -s -X POST "$EP/v3/kv/txn" \
    -H "Content-Type: application/json" \
    -d "{
      \"compare\": [{
        \"target\": \"CREATE\",
        \"key\": \"$(b64 "$LOCK_KEY")\",
        \"create_revision\": \"0\"
      }],
      \"success\": [{
        \"request_put\": {
          \"key\": \"$(b64 "$LOCK_KEY")\",
          \"value\": \"$(b64 "$POD_NAME")\",
          \"lease\": \"$LOCK_LEASE_ID\"
        }
      }],
      \"failure\": []
    }")

  if echo "$RESPONSE" | jq -e '.succeeded == true' >/dev/null 2>&1; then
    # Keep the lease alive in the background for as long as this process is
    # healthy. If this process dies for any reason without reaching
    # release_lock (crash, OOM-kill, eviction, SIGKILL), the lease simply
    # expires after LOCK_LEASE_TTL seconds with nothing left to renew it,
    # and the lock key is deleted automatically by etcd - no permanently
    # stuck lock.
    keepalive_lease "$EP" "$LOCK_LEASE_ID" &
    LOCK_KEEPALIVE_PID=$!
    return 0
  else
    # Didn't win the lock - revoke the lease we just granted rather than
    # leaving it to expire on its own uselessly.
    revoke_lease "$EP" "$LOCK_LEASE_ID"
    LOCK_LEASE_ID=""
    return 1
  fi
}

release_lock() {
  local EP="$1"

  if [[ -n "$LOCK_KEEPALIVE_PID" ]]; then
    kill "$LOCK_KEEPALIVE_PID" 2>/dev/null || true
    wait "$LOCK_KEEPALIVE_PID" 2>/dev/null || true
    LOCK_KEEPALIVE_PID=""
  fi

  if [[ -n "$LOCK_LEASE_ID" ]]; then
    # Revoking the lease atomically deletes every key attached to it
    # (our lock key) - simpler and more certain than a separate deleterange.
    revoke_lease "$EP" "$LOCK_LEASE_ID"
    LOCK_LEASE_ID=""
  else
    # Fallback safety net (shouldn't normally be reached).
    curl -s -X POST "$EP/v3/kv/deleterange" \
      -H "Content-Type: application/json" \
      -d "{\"key\":\"$(b64 "$LOCK_KEY")\"}" >/dev/null 2>&1 || true
  fi
}

# ------------------------------------------------------------
# Prune WORKER_PIDS (background process_job PIDs launched by the main loop)
# down to just the ones still running. Deliberately never touches
# LOCK_KEEPALIVE_PID - see the main loop comment on why that PID must never
# be waited on via a bare `wait`/`wait -n`.
# ------------------------------------------------------------
prune_finished_workers() {
  local pid
  local -a still_running=()
  if (( ${#WORKER_PIDS[@]} > 0 )); then
    for pid in "${WORKER_PIDS[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        still_running+=("$pid")
      fi
    done
  fi
  WORKER_PIDS=("${still_running[@]}")
  for pid in "${!WORKER_KEY[@]}"; do
    if ! kill -0 "$pid" 2>/dev/null; then
      unset "WORKER_KEY[$pid]"
    fi
  done
}

# Worker bookkeeping, shared by prune_finished_workers/dispatch_jobs and the
# main loop. WORKER_KEY maps a worker PID to the job key it is processing, so
# a later poll never starts a second worker for a job this replica is still on.
declare -a WORKER_PIDS=()
declare -A WORKER_KEY=()
declare -A OFFLINE_CHECKED_AT=()

# ------------------------------------------------------------
# Wait for a Linode instance to reach a desired status, up to a timeout.
# Returns 0 if reached, 1 if the timeout elapsed first.
# ------------------------------------------------------------
wait_for_linode_status() {
  local id="$1" desired="$2" timeout="$3"
  local waited=0
  local st
  while true; do
    st=$(linode-cli linodes view "$id" --json | jq -r '.[0].status')
    [[ "$st" == "$desired" ]] && return 0
    if (( waited >= timeout )); then
      return 1
    fi
    sleep 3
    waited=$(( waited + 3 ))
  done
}

# ------------------------------------------------------------
# Fetch pending jobs
# ------------------------------------------------------------
get_jobs() {
  EP="$1"

  KEY=$(b64 "$PREFIX")
  RANGE_END=$(b64 "/vlan-config0")   # etcd range end: everything under the /vlan-config/ prefix

  curl -s -X POST "$EP/v3/kv/range" \
    -H "Content-Type: application/json" \
    -d "{\"key\":\"$KEY\",\"range_end\":\"$RANGE_END\"}"
}

# ------------------------------------------------------------
# Update job status
# ------------------------------------------------------------
update_job_status() {
  EP="$1"
  KEY_RAW="$2"
  VALUE="$3"

  curl -s -X POST "$EP/v3/kv/put" \
    -H "Content-Type: application/json" \
    -d "{\"key\":\"$(b64 "$KEY_RAW")\",\"value\":\"$(b64 "$VALUE")\"}" >/dev/null
}

# ------------------------------------------------------------
# Mark a job failed (used when a wait_for_linode_status call times out).
# Not auto-retried by this controller - see JOB_WAIT_TIMEOUT_SECONDS comment
# above for why that's safe (the DaemonSet pod's own restart loop resubmits
# a fresh pending job on its own for a genuinely transient failure).
# ------------------------------------------------------------
mark_job_failed() {
  local ep="$1" key_raw="$2" current_value="$3" reason="$4" code="${5:-}"
  local failed_value
  failed_value=$(echo "$current_value" | jq \
    --arg reason "$reason" \
    --arg code "$code" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.status = "failed" | .failure_reason = $reason | .failed_at = $ts
     | (if $code == "" then del(.failure_code) else .failure_code = $code end)')
  update_job_status "$ep" "$key_raw" "$failed_value"
}

# ------------------------------------------------------------
# Process single job
# ------------------------------------------------------------
# ------------------------------------------------------------
# Interface generations (see the long comment in 02-script-vlan-attach.sh).
# A job carries `interface_generation`; a job without it predates Linode
# Interfaces support and is always legacy_config.
#   legacy_config: `interfaces` = the full desired list -> one config-update.
#   linode:        `add_interfaces` = Linode Interface objects to POST, one
#                  by one, while the instance is offline. Idempotent: an
#                  object already present (same VLAN label+IP / any VPC) is
#                  skipped, so a re-run after a controller crash is safe.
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

BOOT_RETRIES="${BOOT_RETRIES:-5}"
# A "processing" job this old has no live worker (a worker's lifetime is
# bounded by two JOB_WAIT_TIMEOUT_SECONDS waits plus a few API calls) - its
# controller died mid-job. Without recovery the instance could stay powered
# off forever. See recover_stale_processing_job().
STALE_PROCESSING_SECONDS="${STALE_PROCESSING_SECONDS:-$(( JOB_WAIT_TIMEOUT_SECONDS * 2 + 300 ))}"

# Prints the instance's current Linode Interfaces, normalized. rc 1 on error.
get_linode_interfaces_normalized() {
  local id="$1" raw attempt
  for attempt in 1 2 3; do
    if raw="$(linode_api GET "/linode/instances/${id}/interfaces")" \
       && jq -ce "${LINODE_IFACES_JQ_NORMALIZE} norm_linode_ifaces" <<<"$raw" 2>/dev/null; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Applies the job's interface change to an OFFLINE instance. On any error
# sets APPLY_ERR to the reason and returns 1 (never pretends success).
# (Not returned on stdout: log() writes to stdout too.)
apply_job_interfaces() {
  APPLY_ERR=""
  local value="$1" id gen
  id="$(jq -r '.linode_id' <<<"$value")"
  gen="$(jq -r '.interface_generation // "legacy_config"' <<<"$value")"

  if [[ "$gen" == "linode" ]]; then
    local adds n i item current label ip subnet existing out
    adds="$(jq -c '.add_interfaces // []' <<<"$value")"
    n="$(jq 'length' <<<"$adds")"
    if [[ "$n" -eq 0 ]]; then
      APPLY_ERR="linode-generation job has no add_interfaces"
      return 1
    fi
    for ((i = 0; i < n; i++)); do
      item="$(jq -c ".[$i]" <<<"$adds")"
      if ! current="$(get_linode_interfaces_normalized "$id")"; then
        APPLY_ERR="could not list Linode Interfaces of $id"
        return 1
      fi
      if jq -e '.vlan != null' <<<"$item" >/dev/null; then
        label="$(jq -r '.vlan.vlan_label' <<<"$item")"
        ip="$(jq -r '.vlan.ipam_address' <<<"$item")"
        existing="$(jq -r --arg l "$label" '[.[] | select(.purpose=="vlan" and .label==$l) | .ipam_address] | .[0] // empty' <<<"$current")"
        if [[ -n "$existing" ]]; then
          if [[ "$existing" == "$ip" ]]; then
            log INFO "Linode $id already has VLAN interface $label/$ip - skipping add (idempotent re-run)."
            continue
          fi
          APPLY_ERR="Linode $id already has a VLAN interface on $label with a different address ($existing, wanted $ip)"
          return 1
        fi
        if [[ "$(jq 'length' <<<"$current")" -ge 3 ]]; then
          APPLY_ERR="Linode $id already has 3 interfaces (Linode Interfaces maximum) - cannot add VLAN"
          return 1
        fi
        log INFO "Adding Linode Interface VLAN $label ($ip) to Linode $id"
        if ! out="$(linode_api POST "/linode/instances/${id}/interfaces" "$(jq -nc --arg l "$label" --arg ip "$ip" '{vlan:{vlan_label:$l, ipam_address:$ip}}')")"; then
          APPLY_ERR="interface-add (vlan) failed: $(tr '\n' ' ' <<<"$out" | cut -c1-300)"
          return 1
        fi
      elif jq -e '.vpc != null' <<<"$item" >/dev/null; then
        subnet="$(jq -r '.vpc.subnet_id' <<<"$item")"
        if jq -e 'any(.[]; .purpose=="vpc")' <<<"$current" >/dev/null; then
          log INFO "Linode $id already has a VPC interface - skipping add (one VPC interface per Linode)."
          continue
        fi
        if [[ "$(jq 'length' <<<"$current")" -ge 3 ]]; then
          APPLY_ERR="Linode $id already has 3 interfaces (Linode Interfaces maximum) - cannot add VPC"
          return 1
        fi
        log INFO "Adding Linode Interface VPC subnet $subnet to Linode $id"
        if ! out="$(linode_api POST "/linode/instances/${id}/interfaces" "$(jq -nc --argjson s "$subnet" '{vpc:{subnet_id:$s}}')")"; then
          APPLY_ERR="interface-add (vpc) failed: $(tr '\n' ' ' <<<"$out" | cut -c1-300)"
          return 1
        fi
      else
        APPLY_ERR="unsupported add_interfaces entry: $item"
        return 1
      fi
    done
    # Verify: every requested VLAN is now present.
    if ! current="$(get_linode_interfaces_normalized "$id")"; then
      APPLY_ERR="could not re-list Linode Interfaces of $id for verification"
      return 1
    fi
    if ! jq -e --argjson adds "$adds" '. as $cur | all($adds[] | select(.vlan != null); .vlan as $v | any($cur[]; .purpose=="vlan" and .label==$v.vlan_label and .ipam_address==$v.ipam_address))' <<<"$current" >/dev/null; then
      APPLY_ERR="verification failed: requested VLAN interface not present after interface-add"
      return 1
    fi
    return 0
  fi

  local config_id interfaces out
  config_id="$(jq -r '.current_config_id' <<<"$value")"
  interfaces="$(jq -c '.interfaces' <<<"$value")"
  if ! out="$(linode-cli linodes config-update "$id" "$config_id" --interfaces "$interfaces" --json 2>&1)"; then
    APPLY_ERR="config-update failed: $(tr '\n' ' ' <<<"$out" | cut -c1-300)"
    return 1
  fi

  # Verify against the raw API (not the CLI's filtered output): every
  # requested VLAN (label + IP) and VPC (subnet) must now be on the profile.
  local cfg
  if ! cfg="$(linode_api GET "/linode/instances/${id}/configs/${config_id}")"; then
    APPLY_ERR="could not re-read config $config_id of $id for verification"
    return 1
  fi
  if ! jq -e --argjson want "$interfaces" '(.interfaces // []) as $cur
      | all($want[];
          if .purpose == "vlan" then . as $w | any($cur[]; .purpose=="vlan" and .label==$w.label and .ipam_address==$w.ipam_address)
          elif .purpose == "vpc" then . as $w | any($cur[]; .purpose=="vpc" and .subnet_id==$w.subnet_id)
          else true end)' <<<"$cfg" >/dev/null 2>&1; then
    APPLY_ERR="verification failed: config $config_id does not carry every requested VLAN/VPC interface after config-update"
    return 1
  fi
  return 0
}

# Boots the instance (retrying). rc 1 if every attempt failed.
boot_linode() {
  local value="$1" id gen config_id attempt
  id="$(jq -r '.linode_id' <<<"$value")"
  gen="$(jq -r '.interface_generation // "legacy_config"' <<<"$value")"
  config_id="$(jq -r '.current_config_id // empty' <<<"$value")"
  for ((attempt = 1; attempt <= BOOT_RETRIES; attempt++)); do
    if [[ "$gen" == "legacy_config" && -n "$config_id" && "$config_id" != "null" ]]; then
      linode-cli linodes boot "$id" --config_id "$config_id" >/dev/null 2>&1 && return 0
    else
      linode-cli linodes boot "$id" >/dev/null 2>&1 && return 0
    fi
    log WARN "boot of Linode $id failed (attempt $attempt/$BOOT_RETRIES) - retrying..."
    sleep 5
  done
  return 1
}

# Seconds since an ISO-8601 UTC timestamp; prints nothing if unparsable.
seconds_since() {
  local ts="$1" ts_epoch
  ts_epoch="$(date -u -d "$ts" +%s 2>/dev/null)" || return 0
  echo $(( $(date -u +%s) - ts_epoch ))
}

# A "processing" job is eligible for recovery only if it records when it
# entered processing and that was more than STALE_PROCESSING_SECONDS ago.
is_stale_processing_job() {
  local value="$1" ts age
  [[ "$(jq -r '.status' <<<"$value")" == "processing" ]] || return 1
  ts="$(jq -r '.processing_at // empty' <<<"$value")"
  [[ -n "$ts" ]] || return 1
  age="$(seconds_since "$ts")"
  [[ "$age" =~ ^[0-9]+$ ]] && (( age > STALE_PROCESSING_SECONDS ))
}

# A job that failed with failure_code "offline_timeout" was never seen
# offline by this controller: it gave up waiting for vlan-manager to power
# the node off, or recovered a stale job whose node was still running. If the
# node powers off anyway after that (serialized_shutdown can wait on its
# reboot lock longer than JOB_WAIT_TIMEOUT_SECONDS), nothing would ever boot
# it again. Such a job is resumed (apply + boot) if the instance is offline
# and the failure is younger than OFFLINE_TIMEOUT_RECOVERY_SECONDS.
OFFLINE_TIMEOUT_RECOVERY_SECONDS="${OFFLINE_TIMEOUT_RECOVERY_SECONDS:-$STALE_PROCESSING_SECONDS}"
# Linode API checks for such jobs are rate-limited per job to one per this many seconds.
OFFLINE_TIMEOUT_CHECK_INTERVAL="${OFFLINE_TIMEOUT_CHECK_INTERVAL:-30}"

is_recoverable_offline_timeout_job() {
  local value="$1" ts age
  [[ "$(jq -r '.status' <<<"$value")" == "failed" ]] || return 1
  [[ "$(jq -r '.failure_code // empty' <<<"$value")" == "offline_timeout" ]] || return 1
  ts="$(jq -r '.failed_at // empty' <<<"$value")"
  [[ -n "$ts" ]] || return 1
  age="$(seconds_since "$ts")"
  [[ "$age" =~ ^[0-9]+$ ]] && (( age <= OFFLINE_TIMEOUT_RECOVERY_SECONDS ))
}

get_linode_status() {
  linode-cli linodes view "$1" --json 2>/dev/null | jq -r '.[0].status // empty'
}

process_job() {
  EP="$1"
  KEY_RAW="$2"
  VALUE_RAW="$3"

  local GEN STATUS_IN
  LINODE_ID=$(echo "$VALUE_RAW" | jq -r '.linode_id')
  CONFIG_ID=$(echo "$VALUE_RAW" | jq -r '.current_config_id')
  GEN=$(echo "$VALUE_RAW" | jq -r '.interface_generation // "legacy_config"')
  STATUS_IN=$(echo "$VALUE_RAW" | jq -r '.status')

  if [[ -z "$LINODE_ID" || "$LINODE_ID" == "null" ]]; then
    log INFO "Invalid linode_id. Skipping."
    return
  fi

  if [[ "$GEN" != "linode" && ( -z "$CONFIG_ID" || "$CONFIG_ID" == "null" ) ]]; then
    log INFO "Invalid config_id. Skipping."
    return
  fi

  log INFO "Attempting to mark job $LINODE_ID as processing (generation=$GEN, from status=$STATUS_IN)"

  # -------------------------------
  # Atomic pending → processing (or stale processing → processing)
  # -------------------------------
  # NOTE: compute the "processing" JSON as its own variable first, rather
  # than nesting a `jq '.status=\"processing\"'` filter directly inside this
  # already-double-quoted curl -d "..." string. That nesting doesn't survive
  # bash's quote handling - the backslashes reach jq intact instead of being
  # stripped, jq fails to compile, and the command substitution silently
  # returns empty. That empty value then got base64'd and written to etcd in
  # place of the real job, corrupting it (permanently, if the controller
  # were interrupted before reaching the later "completed" write, since an
  # empty status can never match "pending" again). Hoisting this out avoids
  # the nested-quoting entirely.
  PROCESSING_VALUE="$(echo "$VALUE_RAW" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg pod "$POD_NAME" \
    '.status = "processing" | .phase = "awaiting_offline" | .processing_at = $ts | .processing_by = $pod
     | del(.failure_reason, .failure_code, .failed_at)')"
  if [[ -z "$PROCESSING_VALUE" ]]; then
    log ERROR "Failed to construct 'processing' status JSON for $LINODE_ID (jq error). Skipping this cycle."
    return 1
  fi
  PROCESSING_VALUE_B64="$(b64 "$PROCESSING_VALUE")"

  TXN_RESPONSE=$(curl -s -X POST "$EP/v3/kv/txn" \
    -H "Content-Type: application/json" \
    -d "{
      \"compare\": [{
        \"target\": \"VALUE\",
        \"key\": \"$(b64 "$KEY_RAW")\",
        \"value\": \"$(b64 "$VALUE_RAW")\"
      }],
      \"success\": [{
        \"request_put\": {
          \"key\": \"$(b64 "$KEY_RAW")\",
          \"value\": \"$PROCESSING_VALUE_B64\"
        }
      }],
      \"failure\": []
    }")

  if ! echo "$TXN_RESPONSE" | jq -e '.succeeded == true' >/dev/null 2>&1; then
    log INFO "Another controller already processing $LINODE_ID"
    return
  fi

  if [[ "$STATUS_IN" == "processing" ]]; then
    # Stale-job recovery. If the instance is already running, the dead
    # worker got at least as far as booting it - there is nothing safe to
    # redo here (re-applying needs it offline, and we must never power off
    # a node ourselves). Mark failed; vlan-manager on that node re-checks
    # and resubmits if the change is genuinely missing.
    local cur_status
    cur_status="$(linode-cli linodes view "$LINODE_ID" --json 2>/dev/null | jq -r '.[0].status // empty')"
    if [[ "$cur_status" != "offline" ]]; then
      log WARN "Recovered stale processing job for Linode $LINODE_ID, but the instance is '$cur_status' (not offline) - marking failed; vlan-manager will re-check the node."
      # Same code as a normal offline timeout: if vlan-manager's (late)
      # shutdown lands after this, the node is resumed instead of left off.
      mark_job_failed "$EP" "$KEY_RAW" "$PROCESSING_VALUE" "stale processing job recovered; instance was $cur_status" "offline_timeout"
      return 1
    fi
    log WARN "Recovered stale processing job for Linode $LINODE_ID (instance offline) - resuming."
  elif [[ "$STATUS_IN" == "failed" ]]; then
    # Offline-timeout recovery (see is_recoverable_offline_timeout_job).
    local cur_status
    cur_status="$(get_linode_status "$LINODE_ID")"
    if [[ "$cur_status" != "offline" ]]; then
      log WARN "Offline-timeout job for Linode $LINODE_ID: instance is '$cur_status', not offline - leaving it failed."
      mark_job_failed "$EP" "$KEY_RAW" "$PROCESSING_VALUE" "timeout waiting for offline (recovery re-check: instance $cur_status)" "offline_timeout_rechecked"
      return 1
    fi
    log WARN "Linode $LINODE_ID powered off after its job had timed out waiting for offline - resuming that job (apply + boot)."
  fi

  log INFO "Waiting up to ${JOB_WAIT_TIMEOUT_SECONDS}s for Linode $LINODE_ID to become offline"

  # ---------------------------------------
  # Wait until 02-script has shutdown node (bounded - see JOB_WAIT_TIMEOUT_SECONDS)
  # ---------------------------------------
  if ! wait_for_linode_status "$LINODE_ID" "offline" "$JOB_WAIT_TIMEOUT_SECONDS"; then
    log ERROR "Linode $LINODE_ID did not reach 'offline' within ${JOB_WAIT_TIMEOUT_SECONDS}s - giving up on this job so other queued nodes aren't blocked behind it. Marking failed; needs manual investigation (see docs/TROUBLESHOOTING.md). No config change was made to this instance."
    mark_job_failed "$EP" "$KEY_RAW" "$PROCESSING_VALUE" "timeout waiting for offline" "offline_timeout"
    return 1
  fi

  # Offline: record that the change is now being applied. vlan-manager
  # treats "processing + awaiting_offline" as "the controller is waiting for
  # me to power off" (it finishes the shutdown after a restart) and
  # "processing + applying" as "hands off, wait".
  PROCESSING_VALUE="$(jq -c '.phase = "applying"' <<<"$PROCESSING_VALUE")"
  update_job_status "$EP" "$KEY_RAW" "$PROCESSING_VALUE"

  log INFO "Applying interface change to Linode $LINODE_ID (generation=$GEN)"

  # The instance is OFFLINE from here on. Whatever happens with the
  # interface change, it MUST be booted again - a failed apply used to be
  # ignored (job marked completed); now it is recorded as failed, but the
  # node is still brought back on its previous, unchanged interfaces.
  APPLY_ERR=""
  if ! apply_job_interfaces "$VALUE_RAW"; then
    APPLY_ERR="${APPLY_ERR:-unknown error}"
    log ERROR "Interface change FAILED for Linode $LINODE_ID: $APPLY_ERR - booting it back on its existing interfaces."
  fi

  log INFO "Booting Linode $LINODE_ID"

  if ! boot_linode "$VALUE_RAW"; then
    log ERROR "Boot of Linode $LINODE_ID FAILED after $BOOT_RETRIES attempts - the instance is OFFLINE and needs manual action (linode-cli linodes boot $LINODE_ID)."
    mark_job_failed "$EP" "$KEY_RAW" "$PROCESSING_VALUE" "boot failed - instance offline${APPLY_ERR:+; apply error: $APPLY_ERR}"
    return 1
  fi

  log INFO "Waiting up to ${JOB_WAIT_TIMEOUT_SECONDS}s for Linode $LINODE_ID to become running"

  # Bounded wait - see JOB_WAIT_TIMEOUT_SECONDS. Note the config change and
  # boot have already been issued by this point, so unlike the offline-wait
  # timeout above, giving up here does not mean nothing happened - it means
  # visibility/investigation is needed, not that it's safe to just retry
  # config-update/boot again blindly.
  if ! wait_for_linode_status "$LINODE_ID" "running" "$JOB_WAIT_TIMEOUT_SECONDS"; then
    log WARN "Linode $LINODE_ID did not reach 'running' within ${JOB_WAIT_TIMEOUT_SECONDS}s. Config change and boot were already issued - the node may still come up shortly on its own. Marking failed for visibility; needs manual verification (see docs/TROUBLESHOOTING.md)."
    mark_job_failed "$EP" "$KEY_RAW" "$PROCESSING_VALUE" "timeout waiting for running (config already applied, boot already triggered)${APPLY_ERR:+; apply error: $APPLY_ERR}"
    return 1
  fi

  if [[ -n "$APPLY_ERR" ]]; then
    mark_job_failed "$EP" "$KEY_RAW" "$PROCESSING_VALUE" "interface change failed (instance booted on previous interfaces): $APPLY_ERR"
    return 1
  fi

  # ---------------------------------------
  # Mark completed
  # ---------------------------------------
  FINAL_VALUE=$(echo "$PROCESSING_VALUE" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.status="completed" | .completed_at = $ts | del(.phase)')

  curl -s -X POST "$EP/v3/kv/put" \
    -H "Content-Type: application/json" \
    -d "{\"key\":\"$(b64 "$KEY_RAW")\",\"value\":\"$(b64 "$FINAL_VALUE")\"}" >/dev/null

  log INFO "Job completed for $LINODE_ID"
}

# ------------------------------------------------------------
# One dispatch pass over a get_jobs response: start a background process_job
# worker for every eligible job this replica is not already working on,
# throttled to MAX_CONCURRENT_JOBS.
#
# The main loop calls this on every poll while it holds the leader lock,
# including while earlier workers are still running. It used to be one batch
# per lock hold - the loop waited for every worker of a poll before polling
# again - so a job written mid-batch sat "pending" (its node already powered
# off by vlan-manager) until the whole batch finished. Seen live on fresh LKE
# Standard and LKE-E onboarding: the 2nd/3rd node of a pool stayed offline
# minutes longer than the 1st. Starting jobs while others run is safe for the
# same reason MAX_CONCURRENT_JOBS is: each worker claims its job with a
# pending -> processing CAS, so a duplicate start just loses that CAS.
#
# IMPORTANT: acquire_lock has its own background job (keepalive_lease) that
# never exits on its own. A bare `wait` / `wait -n` / `jobs -rp` would block
# on THAT job too and deadlock the controller, so only the explicitly tracked
# WORKER_PIDS are ever waited on.
# ------------------------------------------------------------
job_in_flight() {
  local key="$1" pid
  for pid in "${!WORKER_KEY[@]}"; do
    if [[ "${WORKER_KEY[$pid]}" == "$key" ]]; then
      return 0
    fi
  done
  return 1
}

# ------------------------------------------------------------
# A "processing" job with no processing_at was claimed by a controller older
# than v1.0.3 (which never recorded when it claimed a job). If that older
# controller was replaced mid-job - which is exactly what an upgrade does -
# nothing would ever finish the job: is_stale_processing_job needs
# processing_at, and vlan-manager's in-flight guard just waits on a
# "processing" job. Found live upgrading v1.0.2 -> v1.0.3 during a scale-up:
# the node stayed un-onboarded forever (and would have stayed powered off
# forever had the old controller died after the shutdown).
# Fix: stamp processing_at = now on such a job (CAS on its exact value, so a
# still-running old worker that moves the job on simply wins). The normal
# stale recovery then takes over after STALE_PROCESSING_SECONDS, which is
# longer than an old worker can still be working on it (its two waits are
# bounded by JOB_WAIT_TIMEOUT_SECONDS each), so the two never overlap.
# ------------------------------------------------------------
is_unstamped_processing_job() {
  jq -e '.status == "processing" and ((.processing_at // "") == "")' <<<"$1" >/dev/null 2>&1
}

stamp_unstamped_processing_job() {
  local EP="$1" KEY_RAW="$2" VALUE_RAW="$3" stamped resp
  stamped="$(jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.processing_at = $ts | .processing_by = (.processing_by // "pre-v1.0.3-controller")' <<<"$VALUE_RAW")" || return 0
  [[ -z "$stamped" ]] && return 0
  resp="$(curl -s --max-time 5 -X POST "$EP/v3/kv/txn" \
    -H "Content-Type: application/json" \
    -d "{\"compare\":[{\"target\":\"VALUE\",\"key\":\"$(b64 "$KEY_RAW")\",\"value\":\"$(b64 "$VALUE_RAW")\"}],
         \"success\":[{\"request_put\":{\"key\":\"$(b64 "$KEY_RAW")\",\"value\":\"$(b64 "$stamped")\"}}],
         \"failure\":[]}")" || return 0
  if jq -e '.succeeded == true' <<<"$resp" >/dev/null 2>&1; then
    log WARN "Job $KEY_RAW is 'processing' with no processing_at (claimed by a controller older than v1.0.3, e.g. one replaced by an upgrade). Recorded the time now; it will be recovered as stale after ${STALE_PROCESSING_SECONDS}s if nothing finishes it first."
  fi
}

dispatch_jobs() {
  local EP="$1" RESPONSE="$2"
  local ITEM KEY_RAW VALUE_RAW STATUS NOW_TS

  while IFS= read -r ITEM; do
    [[ -z "$ITEM" ]] && continue
    KEY_RAW=$(echo "$ITEM" | jq -r '.key | @base64d')
    VALUE_RAW=$(echo "$ITEM" | jq -r '.value | @base64d')

    if job_in_flight "$KEY_RAW"; then
      continue
    fi

    STATUS=$(echo "$VALUE_RAW" | jq -r '.status')

    if [[ "$STATUS" != "pending" ]]; then
      if is_unstamped_processing_job "$VALUE_RAW"; then
        stamp_unstamped_processing_job "$EP" "$KEY_RAW" "$VALUE_RAW"
        continue
      elif is_stale_processing_job "$VALUE_RAW"; then
        log WARN "Found a stale 'processing' job ($KEY_RAW, older than ${STALE_PROCESSING_SECONDS}s) - its worker died mid-job. Recovering."
      elif is_recoverable_offline_timeout_job "$VALUE_RAW"; then
        NOW_TS=$(date +%s)
        if (( NOW_TS - ${OFFLINE_CHECKED_AT[$KEY_RAW]:-0} < OFFLINE_TIMEOUT_CHECK_INTERVAL )); then
          continue
        fi
        OFFLINE_CHECKED_AT[$KEY_RAW]=$NOW_TS
        if [[ "$(get_linode_status "$(jq -r '.linode_id' <<<"$VALUE_RAW")")" != "offline" ]]; then
          continue
        fi
        log WARN "Found an offline-timeout job ($KEY_RAW) whose instance is now offline - recovering."
      else
        continue
      fi
    fi

    # Throttle: block here (on our own tracked worker PIDs only) until a
    # concurrency slot frees up.
    prune_finished_workers
    while (( ${#WORKER_PIDS[@]} >= MAX_CONCURRENT_JOBS )); do
      wait -n "${WORKER_PIDS[@]}" 2>/dev/null || true
      prune_finished_workers
    done

    (
      if ! process_job "$EP" "$KEY_RAW" "$VALUE_RAW"; then
        log WARN "process_job failed or timed out for a job - see prior log lines for which Linode ID and why."
      fi
    ) &
    WORKER_PIDS+=("$!")
    WORKER_KEY[$!]="$KEY_RAW"
  done < <(echo "$RESPONSE" | jq -c '.kvs[]? // empty')
}

# ------------------------------------------------------------
# On graceful shutdown: hand back to "pending" every job this replica
# claimed but has not started changing (phase awaiting_offline, claimed by
# this pod), so the other replica picks it up within seconds instead of
# after STALE_PROCESSING_SECONDS. Nothing has been applied to such a node
# yet, so redoing the job from the start is safe. A job already in phase
# "applying" is left alone (stale recovery handles it, as before). The CAS
# on the exact current value means a job that moved on in the meantime is
# never touched. Found live: deleting the controller pod that held a job
# left the node (already powered off by vlan-manager) offline until stale
# recovery - up to 15 min - which any controller rollout during a scale-up
# would also cause.
# ------------------------------------------------------------
hand_back_unstarted_jobs() {
  local EP="$1" key resp v64 val pend
  [[ -z "$EP" ]] && return 0
  for key in "${WORKER_KEY[@]}"; do
    resp="$(curl -s --max-time 5 -X POST "$EP/v3/kv/range" \
      -H "Content-Type: application/json" \
      -d "{\"key\":\"$(b64 "$key")\"}")" || continue
    v64="$(jq -r '.kvs[0].value // empty' <<<"$resp" 2>/dev/null)"
    [[ -z "$v64" ]] && continue
    val="$(printf '%s' "$v64" | base64 -d 2>/dev/null)" || continue
    if ! jq -e --arg pod "$POD_NAME" \
        '.status == "processing" and .phase == "awaiting_offline" and .processing_by == $pod' \
        <<<"$val" >/dev/null 2>&1; then
      continue
    fi
    pend="$(jq -c '.status = "pending" | del(.phase, .processing_at, .processing_by)' <<<"$val")" || continue
    resp="$(curl -s --max-time 5 -X POST "$EP/v3/kv/txn" \
      -H "Content-Type: application/json" \
      -d "{\"compare\":[{\"target\":\"VALUE\",\"key\":\"$(b64 "$key")\",\"value\":\"$v64\"}],
           \"success\":[{\"request_put\":{\"key\":\"$(b64 "$key")\",\"value\":\"$(b64 "$pend")\"}}],
           \"failure\":[]}")" || continue
    if jq -e '.succeeded == true' <<<"$resp" >/dev/null 2>&1; then
      log INFO "Shutting down: handed job $key back to pending (nothing applied yet) for the other replica."
    fi
  done
}

# ------------------------------------------------------------
# Test seam: lets tests/bash `source` this script and call its functions
# directly (e.g. b64, acquire_lock, process_job) without starting the main
# loop below, which talks to the real etcd/Linode APIs forever. Unset in
# every real deployment - the container always execs this script directly,
# never sources it - so this is a no-op there. See tests/README.md.
# ------------------------------------------------------------
if [[ "${SOURCE_ONLY_FOR_TESTS:-false}" == "true" ]]; then
  return 0 2>/dev/null || exit 0
fi

# ============================================================
# Main Loop
# ============================================================

log INFO "Starting VLAN Config Controller (replica-safe). POD=$POD_NAME"
log INFO "ETCD_ENDPOINTS=$ETCD_ENDPOINTS"

# Best-effort cleanup on graceful termination (SIGTERM from a rollout/
# restart, or a normal script error). This is a courtesy - the lease TTL in
# acquire_lock/release_lock is the real guarantee for cases this can't run
# at all (SIGKILL, OOM-kill, node failure).
CURRENT_EP=""
CLEANED_UP=false
cleanup_on_exit() {
  [[ "$CLEANED_UP" == "true" ]] && return 0
  CLEANED_UP=true
  # Stop our workers first so none moves a job on while it is handed back
  # (they would die with the container anyway once this script exits).
  if (( ${#WORKER_PIDS[@]} > 0 )); then
    kill "${WORKER_PIDS[@]}" 2>/dev/null || true
  fi
  hand_back_unstarted_jobs "${CURRENT_EP:-$(get_healthy_etcd || true)}"
  if [[ -n "$CURRENT_EP" ]]; then
    release_lock "$CURRENT_EP"
  fi
}
trap cleanup_on_exit EXIT
trap 'exit 143' INT TERM

# The lock is held from the first poll that finds work until this replica's
# last worker finishes; every poll in between can start newly written jobs.
HAVE_LOCK=false

while true; do

  EP=$(get_healthy_etcd || true)
  if [[ -z "${EP:-}" ]]; then
    log ERROR "No healthy etcd endpoint reachable. Retrying..."
    sleep 5
    continue
  fi

  if [[ "$HAVE_LOCK" != "true" ]]; then
    if ! acquire_lock "$EP"; then
      sleep 3
      continue
    fi
    HAVE_LOCK=true
    CURRENT_EP="$EP"
  fi

  RESPONSE=$(get_jobs "$EP")

  # NOTE: etcd's v3 JSON gateway omits the "count" field entirely (proto3
  # default-value omission) rather than sending "count":"0" when a range
  # query matches zero keys - so `.count` came back as jq's `null`, not the
  # string "0". The `// "0"` fallback handles a missing field the same as an
  # explicit zero.
  COUNT=$(echo "$RESPONSE" | jq -r '.count // "0"')

  # NOTE: no `set -e` in this loop and every job runs in its own background
  # subshell, so a single job's failure can no longer take down the whole
  # controller or leak the leader lock. A failed job just stays
  # pending/processing and is retried on a later poll (by this replica or
  # another).
  if [[ "$COUNT" != "0" ]]; then
    dispatch_jobs "$EP" "$RESPONSE"
  fi

  prune_finished_workers
  if (( ${#WORKER_PIDS[@]} > 0 )); then
    sleep 3
    continue
  fi

  release_lock "$CURRENT_EP"
  HAVE_LOCK=false
  CURRENT_EP=""
  if [[ "$COUNT" == "0" ]]; then
    sleep 5
  else
    sleep 3
  fi
done
