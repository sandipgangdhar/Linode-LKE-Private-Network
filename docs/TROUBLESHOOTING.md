# Troubleshooting Guide: Linode LKE VLAN Orchestration

This document is the single source of truth for known issues, their causes, and their resolutions. `docs/DEPLOYMENT.md` intentionally does not duplicate this content — if you're chasing an error message or unexpected behavior, start here.

Each entry follows the same structure: **Symptom** (what you actually see), **Cause** (why it happens), **Resolution** (how to fix or work around it). Where relevant, a **Diagnosis** section gives the exact commands to confirm you're looking at this specific issue before acting.

---

## 1. Node pool keeps growing (toward its Max) while nodes sit stuck `Offline`

**Symptom:** the app/VLAN pool's node count keeps climbing toward its configured Max in Cloud Manager, while several nodes show as `Offline` in `kubectl get nodes` and never recover on their own.

**Diagnosis:**
```bash
kubectl get nodes -o wide | grep -i notready
```
In Cloud Manager: Node Pools → look for `Autoscaling (Min X / Max Y)` on the pool `vlan-manager` runs on.

**Cause:** the app/VLAN pool has autoscaling enabled. `vlan-manager` shuts nodes down directly via the Linode API as a normal, expected part of VLAN attachment (see [DEPLOYMENT.md](DEPLOYMENT.md#how-a-single-nodes-vlan-attach-actually-happens-step-by-step)). LKE's cluster-autoscaler has no way to know that shutdown is intentional and temporary — it sees a node go unresponsive, concludes the pool is short on capacity, and provisions a brand-new replacement node to compensate. The original node, meanwhile, is still mid-attach and will come back on its own — but the autoscaler doesn't wait to find out. Repeat this once per node going through the attach cycle, and the pool grows toward its Max while filling up with nodes that are stuck offline for no real reason.

**Resolution:** disable autoscaling (or set Min = Max) on the pool `vlan-manager` runs on. This is a hard prerequisite for this automation, not a tuning knob — see [DEPLOYMENT.md](DEPLOYMENT.md#prerequisites) prerequisite #6. `infra-pool` (etcd/controller/CoreDNS) is unaffected by this issue entirely, since nothing ever shuts those nodes down.

Nodes already stuck offline from this need manual cleanup: confirm via `linode-cli events list` that no VLAN config was ever actually applied to them (check `/vlan-config/<linode-id>` in etcd — if the key is empty or missing, the interface update never landed), then either boot them back up to retry once the pool is fixed-size, or remove them and let the pool re-settle at its intended fixed count.

---

## 2. Nodes stay `Offline` with real `pending` jobs sitting in etcd, and BOTH `vlan-config-controller` replicas go completely silent after startup

**Symptom:** `kubectl logs` for both `vlan-config-controller` replicas shows only the startup banner and nothing after — no polling activity, no errors, nothing. Meanwhile nodes that should be getting their VLAN attached sit `Offline` indefinitely.

**Diagnosis:** confirm jobs actually exist and are `pending`:
```bash
kubectl exec -n kube-system deploy/vlan-config-controller -- sh -c \
  'export ETCDCTL_API=3; etcdctl --endpoints=http://etcd-0.etcd.kube-system.svc.cluster.local:2379 get /vlan-config/ --prefix'
```
Then check the leader lock:
```bash
kubectl exec -n kube-system deploy/vlan-config-controller -- sh -c \
  'export ETCDCTL_API=3; etcdctl --endpoints=http://etcd-0.etcd.kube-system.svc.cluster.local:2379 get /vlan-config-controller/leader'
```
If this returns a value — especially one belonging to a pod that shows `RESTARTS > 0` in `kubectl get pods -n kube-system -l app=vlan-config-controller` — the lock is stuck.

**Cause (fixed as of the current `07-vlan-config-controller-scripts.sh`):** the leader lock previously had no etcd lease/TTL attached to it — it was just a plain key, so nothing would ever expire it automatically. If the holder ever crashed or was killed before reaching `release_lock()`, the key was left behind forever. This could genuinely happen because the script ran under `set -e` with the per-job processing loop piped into a subshell (`... | while read; do process_job; done`) — a single unguarded `linode-cli`/`curl` failure inside `process_job()` could kill the entire controller process outright, mid-job, without ever releasing the lock. Worse, a failed `acquire_lock()` call was handled with a silent `sleep 3; continue` — no log line at all — so both replicas would then loop forever in total silence while real, pending jobs sat completely untouched.

The current script fixes this with an etcd lease (`LOCK_LEASE_TTL=30` seconds, refreshed by a background keepalive every `LOCK_KEEPALIVE_INTERVAL=10` seconds) attached to the lock key, so if the holder ever dies without releasing it cleanly, the lease simply expires within 30 seconds and the other replica can take over. The `set -e` was also removed from the main loop, and the per-job read loop uses process substitution instead of a pipe, so one bad job can no longer take down the whole controller process.

**Resolution — immediate unstick** (only needed on older deployments; current deployments self-heal via the lease TTL within ~30 seconds on their own):
```bash
kubectl exec -n kube-system deploy/vlan-config-controller -- sh -c \
  'export ETCDCTL_API=3; etcdctl --endpoints=http://etcd-0.etcd.kube-system.svc.cluster.local:2379 del /vlan-config-controller/leader'
```

**Resolution — permanent fix:** confirm the `vlan-manager-scripts` ConfigMap actually reflects the current, lease-backed version of the script:
```bash
kubectl -n kube-system get cm vlan-manager-scripts -o jsonpath='{.data.07-vlan-config-controller-scripts\.sh}' | grep -n "LOCK_LEASE_TTL"
```
If that comes back empty, the ConfigMap is stale (usually from a manual edit that didn't get re-synced). Refresh it from the repo and restart the controller:
```bash
cd manifests
kubectl -n kube-system delete cm vlan-manager-scripts --ignore-not-found
kubectl -n kube-system create cm vlan-manager-scripts --from-file=../scripts
kubectl rollout restart deployment/vlan-config-controller -n kube-system
```

---

## 3. VLAN IP Controller (REST API) pod not starting

**Diagnosis:**
```bash
kubectl logs -f deployment/vlan-ip-controller -n kube-system
```
(Flask/Werkzeug output goes straight to the container's own stdout now, so `kubectl logs` shows everything, including startup errors and crashes - no need to `exec` into the pod to read a redirected log file. See entry 14 if this predates that fix.)

**Possible causes:**
- Missing or incorrect `linode-cli` configuration (`LINODE_CLI_CONFIG` / `LINODE_API_KEY` not set correctly in the `vlan-manager-secrets` Secret — see [Secrets vs ConfigMap](DEPLOYMENT.md#secrets-vs-configmap)).
- `REGION` or `ETCD_ENDPOINTS` environment variable missing or empty — check with `kubectl exec -n kube-system deploy/vlan-ip-controller -- env`.
- The readiness probe (`GET /health`) failing because Linode's API or etcd isn't reachable from the pod.

**Resolution:** ensure `linode-cli` is configured correctly, and confirm `/health` succeeds directly:
```bash
linode-cli configure
kubectl exec -n kube-system deploy/vlan-ip-controller -- curl -s http://localhost:8080/health
```

---

## 4. VLAN Manager DaemonSet pods not ready

**Diagnosis:**
```bash
kubectl logs -f daemonset/vlan-manager -n kube-system
```

**Possible causes:**
- Network interfaces not configured yet (normal during an active attach cycle — check whether the pod's log shows it's actively progressing, not stuck).
- Routes not pushed successfully.
- `/allocate` calls to `vlan-ip-controller` failing (see entries 5 and 6 below) — the DaemonSet's retry loop only allows 5 attempts, so a slow or erroring controller surfaces here as `"IP allocation failed after 5 attempts"`.

**Resolution:** re-run `00-Orchestration-script.sh` and monitor logs; if the underlying cause is `vlan-ip-controller` itself, fix that first (entries 3/5/6) and the DaemonSet will recover on its own on the next retry.

---

## 5. IP allocation failing / `/allocate` returns 500 Internal Server Error

**Diagnosis:**
```bash
kubectl logs -n kube-system -l app=vlan-ip-controller --tail=100
```

**Possible causes:**
- The IP range in the configured `SUBNET` is exhausted.
- `vlan-ip-controller` pods aren't `Ready` (see entry 3).
- A malformed Linode API response — e.g. `"data": null` or `"interfaces": null` on a particular instance/config, rather than an empty list. `scripts/06-rest-api.py`'s `fetch_assigned_ips()` guards against this with `.get(...) or []` fallbacks. If you see `'NoneType' object is not iterable` in the logs, the ConfigMap is likely stale and doesn't reflect this fix:
    ```bash
    kubectl -n kube-system get cm vlan-manager-scripts -o jsonpath='{.data.06-rest-api\.py}' | grep -n 'config_view.get("interfaces")'
    ```
    If that doesn't match the repo's current script, re-create the ConfigMap and restart the deployment:
    ```bash
    cd manifests
    kubectl -n kube-system delete cm vlan-manager-scripts --ignore-not-found
    kubectl -n kube-system create cm vlan-manager-scripts --from-file=../scripts
    kubectl rollout restart deployment/vlan-ip-controller -n kube-system
    ```

**Resolution — query what's actually allocated:** there is no `/mnt/vlan-ip/vlan-ip-list.txt` file anymore — the source of truth is etcd, exposed through the controller's own API:
```bash
kubectl exec -n kube-system deploy/vlan-ip-controller -- curl -s http://localhost:8080/api/v1/vlan-ips
```

---

## 6. `/allocate` is very slow on the first call (takes 1–3+ minutes)

**Symptom:** the very first `/allocate` request (or the first one after the cache expires) takes noticeably longer than subsequent ones — sometimes minutes on larger accounts.

**Cause: this is expected behavior, not a bug**, for accounts with many Linode instances. `fetch_assigned_ips()` does a full, serial scan (2 sequential API calls per instance) of every Linode in the region before it can compute which VLAN IPs are already in use. With caching disabled, every single node's onboarding request re-triggers this full scan from scratch.

**Resolution:** set `CACHE_TTL_SECONDS` in `manifests/00-vlan-manager-configmap.yaml` (default `"30"`) so repeated `/allocate` calls within that window reuse one recent scan instead of each re-scanning independently:
```bash
kubectl apply -f 00-vlan-manager-configmap.yaml
kubectl rollout restart deployment/vlan-ip-controller -n kube-system
```
This does **not** introduce a duplicate-IP risk — the actual allocation guard is an atomic etcd compare-and-swap on `/vlan/ip/<ip>`, entirely independent of this cache. The cache only affects how often the (slow) full account scan runs, not correctness.

If `curl` appears to hang with no response at all, tail the pod's logs live during the request to confirm it's actively progressing through instances (look for `[DEBUG] Found VLAN IP from Linode: ...` lines) rather than genuinely stuck:
```bash
kubectl logs -f -n kube-system <vlan-ip-controller-pod>
```
If the log goes completely silent mid-scan with no new lines, that's a real hang worth investigating separately (e.g. an unresponsive etcd endpoint, or a Linode API call with no timeout).

**Related, now fixed:** `app.run(...)` previously had no `threaded=True`, so Werkzeug's dev server could only handle one request at a time - a slow `/allocate` scan on a cold cache blocked the concurrent `/health` probe long enough to trip liveness/readiness failures and get the pod killed by kubelet, turning this documented-as-benign slow-first-call behavior into an actual crash loop under real load (e.g. several nodes onboarding at once against a fresh cluster). See entry 14 below.

---

## 7. etcd / `vlan-config-controller` / CoreDNS pods stuck `Pending`

**Diagnosis:**
```bash
kubectl describe pod <pod-name> -n kube-system
```
Look for `0/N nodes are available: node(s) didn't match Pod's node affinity/selector`.

**Cause:** these components are pinned via `nodeSelector: infra-pool: "true"` (see `manifests/08-etcd-StatefulSet-3node.yaml` and `manifests/10-vlan-config-controller.yaml`), but no node in the cluster currently carries that label/taint.

**Resolution:** create the dedicated `infra-pool` node pool (minimum 3 nodes — required by etcd's pod anti-affinity) with label `infra-pool=true` and taint `infra-pool=true:NoSchedule` *before* running the orchestration script. See [DEPLOYMENT.md](DEPLOYMENT.md#why-a-dedicated-infra-pool-node-pool) for the full rationale and exact steps. If the pool already exists but pods are still `Pending`, double-check the label actually landed:
```bash
kubectl get nodes --show-labels | grep infra-pool
```

---

## 8. A node hosting etcd/CoreDNS/`vlan-config-controller` keeps getting shut down for VLAN attachment

**Cause:** these components aren't isolated on the dedicated `infra-pool` yet, so Kubernetes' default scheduler placed them on a regular node that `vlan-manager` later cycles for VLAN attachment, same as any other node. The `serialized_shutdown` lock/quorum-check logic in `scripts/02-script-vlan-attach.sh` exists specifically to prevent this from breaking the cluster outright — it refuses to shut a node down if doing so would break etcd quorum, and serializes critical-node reboots one at a time rather than letting multiple happen concurrently. But this is a safety net, not something to rely on routinely: it adds real deployment latency (each critical-node reboot involves an atomic etcd lock acquisition, a 30-second replication wait, and a 15-second stabilization wait before the shutdown even starts), and it doesn't eliminate the underlying risk, just slows it down enough to reduce the odds of a bad outcome.

**Resolution:** apply the `infra-pool` isolation described in [DEPLOYMENT.md](DEPLOYMENT.md#why-a-dedicated-infra-pool-node-pool) — pin etcd and `vlan-config-controller` via `nodeSelector`/`tolerations` (already the default in the manifests) and manually patch CoreDNS the same way, onto nodes `vlan-manager` never touches.

---

## 9. PersistentVolumeClaim (PVC) not available / initializer job hangs

**Diagnosis:**
```bash
kubectl describe pvc vlan-ip-pvc -n kube-system
kubectl describe job vlan-ip-initializer -n kube-system
kubectl logs job/vlan-ip-initializer -n kube-system
```

**Cause — known gap:** as of the current manifests, `manifests/05-vlan-ip-initializer-job.yaml` does not actually mount the PVC defined in `manifests/02-vlan-ip-pvc.yaml` into the initializer Job. The job's script writes to `/mnt/vlan-ip/`, which won't exist as a real, persistent mount without a volume mount in the Job spec. If the initializer Job fails, or the orchestration script appears to hang for roughly 10 minutes at `"Waiting for Initializer Job to complete"` (its `kubectl wait` timeout is 600 seconds), this is very likely why.

**Resolution:** this is a genuine code gap, not something resolvable purely through configuration — either add the missing volume mount to the Job spec, or remove the initializer/PVC's dependency on persistent storage if it isn't actually needed (the job's real output, the discovered IP list, ends up synced into etcd regardless — see [DEPLOYMENT.md](DEPLOYMENT.md#components) for `vlan-ip-controller`). Ask if you want this fixed.

---

## 10. VPN tunnel connectivity issues

**Diagnosis:**
```bash
ip route show | grep <DEST_SUBNET>
```

**Resolution:** verify the VPN tunnel configuration and routing policies on both ends. A route existing in `ip route show` only confirms the *local* node knows where to send traffic — it doesn't confirm the remote end is answering. Some things that look like failures here are actually expected and benign:
- A VPN gateway not responding to `ping` on its own VLAN IP is common — many gateway appliances filter ICMP to themselves while still routing transit traffic correctly.
- `traceroute` showing `* * *` for hops after the first is also normal — intermediate devices frequently drop/ignore the TTL-expired ICMP responses `traceroute` depends on, without that indicating a routing problem.
- To get a genuine end-to-end confirmation, use a TCP-based `traceroute` against a real port the destination is listening on (`traceroute -T -p 443 <destination-ip>`) and check that the *final* hop is the actual destination responding — combined with the TTL of a successful `ping` to that same destination (each hop decrements TTL by 1 from the sender's starting value, so you can cross-check the hop count against `traceroute`'s output).

---

## 11. `ENABLE_FIREWALL` on LKE Enterprise (Cilium) clusters

**Background:** `create_and_attach_firewall()` in `scripts/02-script-vlan-attach.sh` hardcodes Calico-specific inbound allow rules (BGP TCP `179`, Typha TCP `5473`, IPIP/`IPENCAP` protocol) alongside generic Kubernetes ports (kubelet health, DNS, NodeBalancer ranges). The firewall's `inbound_policy` is `DROP`, so only what's explicitly listed gets through. This ruleset matches Standard LKE's typical Calico CNI, but LKE Enterprise clusters seen in this project run Cilium instead, which uses entirely different traffic (VXLAN/Geneve UDP encapsulation, its own health-check ports) — none of which are in this allow-list. Enabling this custom firewall on a Cilium cluster could silently block legitimate cross-node CNI traffic.

**Resolution — fixed:** `create_and_attach_firewall()` now checks `LKE_CLUSTER_TYPE` first and unconditionally skips creating/attaching this custom firewall on Enterprise clusters, **regardless of what `ENABLE_FIREWALL` is set to.** This is deliberate, not a bug: LKE Enterprise clusters come with their own managed firewall by default, and this function's Calico-oriented rules would be redundant at best and could conflict with real Cilium traffic at worst. You'll see this logged explicitly (`"LKE Enterprise detected - skipping custom firewall creation regardless of ENABLE_FIREWALL..."`) rather than it silently doing nothing.

On Standard LKE, `ENABLE_FIREWALL` still behaves exactly as documented — it creates/attaches the Calico-oriented firewall when set to `"true"`.

If you specifically need a custom Linode Cloud Firewall in addition to LKE-E's managed one, the override in `create_and_attach_firewall()` would need to be relaxed, and the inbound rules would need Cilium-appropriate ports added first — don't just remove the override without also fixing the ruleset, or you risk blocking real CNI traffic.

---

## 12. Autoscaled nodes take a long time to become usable, and jobs sit `failed` with no automatic retry

**Symptom:** during a cluster-autoscaler scale-up burst, new nodes join the cluster but stay unusable to customer workloads for a long time — Kyverno's `linode-lke-vlan-gating` policy requires `vlan-ready=true` on every application pod, and `mark_node_vlan_ready()` doesn't set that label until VLAN/VPC attachment finishes for that node. (The `vlan-not-ready` taint itself is permanent and unrelated to this timing — it's not what's newly blocking anything here.)

**Cause (fixed as of the current `07-vlan-config-controller-scripts.sh`):** the controller previously processed one pending job at a time, in a single serial loop, with no timeout on the "wait for Linode to report `offline`" and "wait for Linode to report `running`" polling loops. During a burst of N simultaneous new nodes, the Nth node's VLAN attach couldn't even start until the N-1 nodes ahead of it had fully finished their own shutdown/reconfigure/boot cycle — and if any single node's cycle ever got stuck (see entry 8 / the `shutting_down`-stuck-instance case), every node queued behind it stalled indefinitely too, since the loop was blocked waiting on that one job forever.

**Resolution — fixed:** the controller now processes up to `MAX_CONCURRENT_JOBS` (default `5`, ConfigMap-tunable) pending jobs at once instead of one at a time, and each of the two wait loops gives up after `JOB_WAIT_TIMEOUT_SECONDS` (default `300`, ConfigMap-tunable) rather than waiting forever.

**What happens when a job times out:** its etcd entry is marked `status: "failed"`, with `failure_reason` (e.g. `"timeout waiting for offline"` or `"timeout waiting for running (config already applied, boot already triggered)"`) and `failed_at` fields added. The controller does **not** automatically retry a failed job — but in practice this still self-heals in the common case: the `vlan-manager` DaemonSet pod on that node resubmits a fresh `"pending"` job on its own the next time its container restarts and finds VLAN still not attached (`configure_interfaces()` unconditionally overwrites whatever job entry is already there). A job that keeps failing repeatedly means the underlying Linode instance genuinely needs manual investigation (same diagnosis steps as entry 8), not a longer timeout.

**Diagnosis — find failed jobs:**
```bash
kubectl exec -n kube-system deploy/vlan-config-controller -- sh -c \
  'export ETCDCTL_API=3; etcdctl --endpoints=http://etcd-0.etcd.kube-system.svc.cluster.local:2379 get /vlan-config/ --prefix' \
  | grep -B1 '"status":"failed"'
```
The `failed` IP allocation isn't stuck forever either — since a failed job stops counting as "in-flight" once it's no longer `pending`/`processing`, `scripts/11-vlan-ip-reconciler.sh` will eventually reclaim its VLAN IP back to the pool through its normal two-sighting confirmation process (see [DEPLOYMENT.md](DEPLOYMENT.md#vlan-ip-pool-reconciliation)) if the node never comes back on its own.

**Related, separate fix in the same change:** `scripts/02-script-vlan-attach.sh` now annotates a node `cluster-autoscaler.kubernetes.io/scale-down-disabled=true` as soon as it starts (before we even know if VLAN is attached yet), and clears the annotation once `mark_node_vlan_ready()` runs. This closes a related gap: a node still mid-onboarding has no workload pods yet (the `vlan-not-ready` taint is blocking them), which cluster-autoscaler's idle-node detection can misread as "this node is idle, scale it down" — potentially culling a node that's already partway through (or about to start) its VLAN attach, wasting the whole onboarding cost and making the next scale-up attempt start from zero again.

---

## 13. Kyverno's own pods stuck `Pending` after install

**Symptom:** right after `install_kyverno()` runs (Step 7 of `00-Orchestration-script.sh`), `kubectl get pods -n kyverno` shows all 4 Deployments (`kyverno-admission-controller`, `kyverno-background-controller`, `kyverno-cleanup-controller`, `kyverno-reports-controller`) stuck `0/1 Pending`, and the script itself hangs at `Waiting for deployment "kyverno-admission-controller" rollout to finish: 0 of 1 updated replicas are available...`.

**Diagnosis:**
```bash
kubectl describe deployment kyverno-admission-controller -n kyverno
```
Look for `Node-Selectors: kubernetes.io/os=linux` and `Tolerations: <none>` in the pod template, and, on the actual Pod, a scheduling event like `0/N nodes are available: N node(s) had untolerated taint {vlan-not-ready: true}, N node(s) had untolerated taint {infra-pool: true}`.

**Cause:** Kyverno's upstream install manifest ships with zero tolerations and no `nodeSelector` — it assumes it can schedule anywhere. On this project's clusters, both node pools carry a custom taint (`infra-pool` on `infra-pool`, the permanent `vlan-not-ready` on the app pool), so with no patch, Kyverno has no node anywhere in the cluster it's allowed to land on.

**Resolution — fixed as of the current `00-Orchestration-script.sh`:** `install_kyverno()` now patches all 4 Kyverno Deployments immediately after install, pinning them to `infra-pool` (`nodeSelector: infra-pool: "true"` plus a toleration for that taint) — the same place etcd/`vlan-config-controller`/CoreDNS already run. If you installed Kyverno manually outside the script (or are running an older version of it), apply the same patch by hand:
```bash
for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
  kubectl patch deployment "$d" -n kyverno --type strategic -p '{
    "spec": {"template": {"spec": {
      "nodeSelector": {"infra-pool": "true"},
      "tolerations": [{"key": "infra-pool", "operator": "Equal", "value": "true", "effect": "NoSchedule"}]
    }}}
  }'
done
```

**Related, separate issue you may hit at the same install step:** `kubectl create -f <kyverno-install-url>` can time out with `failed to download openapi: ... dial tcp ...:6443: connect: operation timed out` — this is `kubectl`'s client-side OpenAPI schema fetch (triggered because the install manifest is a large, remote, multi-CRD bundle) timing out independently of whether the cluster itself is healthy. Fixed the same way: the current script passes `--validate=false` to skip that fetch (server-side validation still happens) and retries a few times. If you see this on an older script version, either update it or re-run the `kubectl create` command by hand with `--validate=false` added.

---

## 14. `vlan-ip-controller` pods crash-looping under load (`CrashLoopBackOff`, liveness `EOF`)

**Symptom:** `kubectl get pods -n kube-system -l app=vlan-ip-controller` shows pods cycling through `Running` → `CrashLoopBackOff`, restart counts climbing, `READY 0/1`. Events show `Unhealthy: Liveness probe failed: Get "http://<pod-ip>:8080/health": EOF`. The pod that gets killed usually shows a clean `Exit Code: 0` (not OOMKilled, not a Python traceback) - kubelet's SIGTERM after repeated liveness failures, caught gracefully by the process. Most likely to show up on a fresh cluster with several nodes onboarding (requesting VLAN IPs) around the same time.

**Diagnosis:** `kubectl logs` on this pod alone won't show much (see the logging note below) - check `kubectl describe pod` for the `Unhealthy`/`Killing` events, and correlate timing against `/allocate` activity in the logs of whichever replica was actually handling requests.

**Cause (fixed as of the current `06-rest-api.py`):** Flask's `app.run(...)` had no `threaded=True`, so Werkzeug's built-in dev server processed exactly one request at a time. `/allocate` can legitimately block for 1-3+ minutes on a cold cache (see entry 6 - a full serial scan of every Linode instance in the region), and while it's blocked, the *same process* can't concurrently answer the `/health` probe - the probe request just sits until it times out. Three consecutive failures (the default `#failure=3` on both probes) gets the pod killed. With 3 replicas each keeping their own independent, initially-cold cache, and several nodes all requesting IPs at once on a fresh cluster, this was close to guaranteed to happen rather than a rare edge case.

**Resolution — fixed:** `app.run(host="0.0.0.0", port=8080, debug=False, threaded=True)` lets Werkzeug handle each request on its own thread, so a slow `/allocate` no longer blocks `/health`. This does **not** introduce a duplicate-IP risk - the actual allocation guard is an atomic etcd compare-and-swap transaction in `allocate_ip()`, not anything that depended on requests being serialized. That transaction already had to be race-safe across this app's 3 separate replicas (which share no memory at all), so one more thread within a single process doesn't change what etcd was already arbitrating.

**Related fix, same change - container logs were invisible:** the container command used to redirect the whole process's stdout/stderr into `/tmp/flask.log` *inside* the container (`exec python3 ... > /tmp/flask.log 2>&1`), so `kubectl logs` only ever showed the shell's `echo`/`cp` lines from before that redirect took effect - nothing from Flask/Werkzeug itself, including any crash output, was visible via `kubectl logs`. Diagnosing this issue originally required `kubectl exec <pod> -- cat /tmp/flask.log` while the pod happened to still be alive, racing the next restart. Fixed by removing the redirect entirely (`manifests/06-vlan-ip-controller-deployment.yaml` and the `post-migration/` copy) - Flask's output now goes straight to the container's own stdout/stderr, so `kubectl logs -n kube-system <pod>` shows it directly, including on crash. The app's own structured allocation log (`log()` in `06-rest-api.py`) is unaffected - it separately writes to `/tmp/allocate-ip.log` regardless of this change.

---

## 15. Cluster-wide deadlock: no node ever becomes `Ready` (LKE Enterprise/Cilium), or several LKE system Deployments sit `Pending` forever (LKE Standard/Calico)

**Symptom (Enterprise):** every node stays `NotReady` indefinitely, `kubectl get pods -n kube-system -l k8s-app=cilium` shows every Cilium agent in `CrashLoopBackOff`, and their logs repeat `"Still waiting for Cilium Operator to register CRDs"` forever. `kubectl get pods -n kube-system -l io.cilium/app=operator` shows `cilium-operator` itself stuck `Pending` with **zero** nodes ever available to it. This is a full cluster deadlock, not a partial degradation - CNI never comes up, so no node can ever satisfy kubelet's Ready condition, so `cilium-operator` (a plain Deployment, not a DaemonSet) can never find a schedulable node either.

**Symptom (Standard):** less severe but the same root cause - `calico-kube-controllers`, `calico-typha-autoscaler`, `coredns`/`workload-coredns`, `coredns-autoscaler`, `konnectivity-agent`, `konnectivity-autoscaler`, and the `csi-linode-controller` StatefulSet can all sit `Pending` indefinitely. Nodes themselves still reach `Ready` (Calico's own per-node agent is a DaemonSet with its own implicit taint tolerances), but cluster DNS, the CSI provisioner (so PVCs never bind - directly blocks etcd), and Calico's controller/autoscaler don't come up.

**Diagnosis:**
```bash
kubectl describe pod -n kube-system -l io.cilium/app=operator   # Enterprise
kubectl get pods -n kube-system -o wide | grep -v Running        # either type
```
Look for `0/N nodes are available: N node(s) had untolerated taint {infra-pool: true}, N node(s) had untolerated taint {vlan-not-ready: true}` in the Pending pod's events.

**Cause:** these are all LKE-managed `kube-system` workloads that ship with **no tolerations of their own** - their upstream manifests assume they can schedule anywhere. This project's own workloads carry explicit tolerations (see `manifests/07-vlan-manager-daemonset.yaml`'s header comment), and `install_kyverno()` already patched Kyverno's own 4 Deployments for the same reason - but until this fix, nothing patched *these* LKE-shipped ones. The moment both node pools carry a custom taint from day one (this project's own documented default setup - see [Why a dedicated infra-pool node pool](DEPLOYMENT.md#why-a-dedicated-infra-pool-node-pool)), every node in the cluster is tainted and none of these have anywhere left to schedule. Confirmed by reproducing the full deadlock end-to-end on a fresh LKE Enterprise cluster, and the Standard-side Pending pods on a fresh LKE Standard cluster, in the same session.

**Resolution — fixed:** `auto_pin_lke_system_components()` in `00-Orchestration-script.sh` now pins all of these (whichever actually exist on this cluster type - each is checked defensively, not cluster-type-branched) to `infra-pool`, the same nodeSelector+toleration pattern as `auto_pin_coredns()`/Kyverno, called automatically right after `ensure_infra_pool()` succeeds on every deploy. If you're on an older version of this script or patched a cluster manually before this fix existed, apply the same pattern by hand:
```bash
# Pins a workload to infra-pool, KEEPING the tolerations it already has
# (a merge patch replaces the whole tolerations list - see TROUBLESHOOTING #15).
pin_infra() {  # usage: pin_infra <kind> <name> [namespace]
  local ns="${3:-kube-system}" t='{"key":"infra-pool","operator":"Equal","value":"true","effect":"NoSchedule"}'
  kubectl -n "$ns" patch "$1" "$2" --type merge -p "$(kubectl -n "$ns" get "$1" "$2" -o json | jq -c --argjson t "$t" \
    '{spec:{template:{spec:{nodeSelector:{"infra-pool":"true"},tolerations:(((.spec.template.spec.tolerations // []) - [$t]) + [$t])}}}}')"
}
for d in cilium-operator calico-kube-controllers calico-typha-autoscaler coredns-autoscaler konnectivity-agent konnectivity-autoscaler konnectivity-agent-autoscaler; do
  kubectl get deployment "$d" -n kube-system &>/dev/null && pin_infra deployment "$d"
done
kubectl get statefulset csi-linode-controller -n kube-system &>/dev/null && {
  pin_infra statefulset csi-linode-controller
  kubectl delete pod -n kube-system -l app=csi-linode-controller  # StatefulSets don't recreate an already-Pending pod on template change alone
}
```
**Every node stays `NotReady` on LKE Enterprise even though `cilium-operator` is pinned** (`cni plugin not initialized`; the `cilium-operator` pod is `Pending` with `node(s) had untolerated taint {node.kubernetes.io/not-ready}`): it was pinned by v1.0.3 or earlier, or by hand with a patch that set `tolerations` to only the infra-pool entry. A merge patch replaces the whole list, so `cilium-operator` lost the `not-ready` toleration it ships with and cannot schedule onto nodes that are NotReady because it isn't running. Found live on a fresh LKE-E cluster whose app pool was tainted from the start (the orchestration script then also waited out CoreDNS's 5-minute rollout timeout first). Fixed in v1.0.4 (the pin keeps existing tolerations, and `cilium-operator` always gets the ones LKE ships it with; a re-run repairs it). To repair by hand:
```bash
kubectl -n kube-system patch deployment cilium-operator --type json -p '[{"op":"add","path":"/spec/template/spec/tolerations/-","value":{"key":"node.kubernetes.io/not-ready","operator":"Exists"}},{"op":"add","path":"/spec/template/spec/tolerations/-","value":{"key":"node.cilium.io/agent-not-ready","operator":"Exists"}},{"op":"add","path":"/spec/template/spec/tolerations/-","value":{"key":"node.cloudprovider.kubernetes.io/uninitialized","operator":"Exists"}}]'
```
Nodes turn Ready within about a minute (verified live).

This same set also needs moving *off* `infra-pool` during migration - `post-migration-consolidate.sh`'s Step 5 now does this automatically; see [Migration: Retiring infra-pool](DEPLOYMENT.md#migration-retiring-infra-pool).

---

## 16. `vlan-ip-reconciler` fails every run - scheduled *and* manual - with `ETCD_ENDPOINTS: ETCD_ENDPOINTS not set`

**Symptom:** `kubectl get jobs -n kube-system | grep reconciler` shows every job `Failed`, including ones from the CronJob's own 15-minute schedule (not just manual triggers). `kubectl logs job/vlan-ip-reconciler-<...>` shows exactly one line: `/tmp/reconciler.sh: line 59: ETCD_ENDPOINTS: ETCD_ENDPOINTS not set`. This means the reconciler has **never successfully run once** since deployment - it fails at the same `: "${ETCD_ENDPOINTS:?...}"` guard on line 59 of the script, immediately, every time.

**Diagnosis:**
```bash
kubectl get cronjob vlan-ip-reconciler -n kube-system -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].env[?(@.name=="ETCD_ENDPOINTS")]}'
```
If this prints `{"name":"ETCD_ENDPOINTS"}` with no `"value"` field at all, this is it.

**Cause (fixed as of the current `00-Orchestration-script.sh`):** Step 10 (deploying `11-vlan-ip-reconciler-cronjob.yaml`) called `envsubst '${ETCD_ENDPOINTS}'` without first exporting `ETCD_ENDPOINTS` itself. Every other `envsubst '${ETCD_ENDPOINTS}'` call site in the script is wrapped in its own function that exports the variable right before use and `unset`s it right after (see e.g. `apply_vlan_config_controller()`). Step 10 had no such wrapper - it silently relied on whichever step ran immediately before it having left `ETCD_ENDPOINTS` set, but the immediately-preceding step (`Create_vlan_manager_daemonset`) always `unset`s it right after its own use. The result: `envsubst` substituted an empty string, and the deployed CronJob's `ETCD_ENDPOINTS` env var ended up with no value at all. Confirmed live against a real cluster: both the CronJob's own scheduled run *and* the manual-trigger command this same README documents (`kubectl create job --from=cronjob/vlan-ip-reconciler ...`) failed identically, immediately, every time.

**Resolution — fixed:** Step 10 now exports `ETCD_ENDPOINTS` itself (based on node count, same pattern as every other step) immediately before its own `envsubst` call, and `unset`s it after. If you deployed with an older script version, re-run `00-Orchestration-script.sh` (idempotent), or fix the live CronJob directly:
```bash
export ETCD_ENDPOINTS="http://etcd-0.etcd.kube-system.svc.cluster.local:2379,http://etcd-1.etcd.kube-system.svc.cluster.local:2379,http://etcd-2.etcd.kube-system.svc.cluster.local:2379"  # or the 1-endpoint form on a <3-node cluster
cd manifests
envsubst '${ETCD_ENDPOINTS}' < 11-vlan-ip-reconciler-cronjob.yaml | kubectl apply -f -
unset ETCD_ENDPOINTS
```

---

## 17. `vlan-ip-reconciler` repeatedly logs the subnet's network/gateway/broadcast address as an "orphan candidate"

**Symptom:** every reconciler run (or every other run, once past first-sighting) logs something like `Releasing confirmed orphaned IP: 10.x.x.0` followed by `-> {"error":"IP address 10.x.x.0 is reserved and cannot be released."}` - for the subnet's network address, its first usable host (the conventional gateway), and its broadcast address. This is **not** a correctness bug - `/release`'s own reserved-address guard (`06-rest-api.py`) always correctly refuses these, so nothing is ever actually released - but it's permanent log noise and a wasted Linode-scan-driven release attempt on every confirmed-candidate run, forever.

**Cause (fixed as of the current `11-vlan-ip-reconciler.sh`):** `05-script-ip-list-initialize.sh` permanently marks a subnet's network/gateway/broadcast addresses as "used" in etcd so `/allocate` can never hand them out - by design, they're never supposed to be released. But they also never show up in a *real* Linode VLAN attachment scan either, since nothing is ever actually attached at those addresses. The reconciler's orphan-candidate computation (etcd-used minus real-Linode-attachments minus in-flight-jobs) had no exclusion for this case, so these three addresses matched "used in etcd, not really attached" on every single run - the exact same shape as a genuine orphan.

**Resolution — fixed:** added `ip_is_reserved()` (mirrors `reserved_set()` in `06-rest-api.py` exactly - network address, broadcast address, first usable host) and excluded matching addresses from `ETCD_USED_IPS` before candidate computation, so they never enter the orphan-detection logic at all. If you're on an older script version, this is harmless to leave as-is (nothing is ever actually released) but noisy - update to pick up the fix.

---

## 18. LKE Enterprise cluster unreachable after creation (`TLS handshake timeout` / `context deadline exceeded`, every retry)

**Symptom:** `kubectl` against a freshly-created LKE Enterprise cluster's kubeconfig fails every single request with `net/http: TLS handshake timeout` or `context deadline exceeded`, persisting for many minutes - long past any reasonable control-plane bootstrap time. Worker nodes may show as `ready` at the Linode API level (`linode-cli lke pools-list`) the whole time; this is purely an API-reachability problem, not a provisioning-in-progress one.

**Diagnosis:**
```bash
linode-cli lke cluster-acl-view <cluster-id> --json
```
If this shows `"acl": {"enabled": true, "addresses": {"ipv4": [], "ipv6": []}}}` - an empty allowlist with the ACL enabled - that's it: **every** client, including yours, is blocked.

**Cause:** this is genuinely an LKE Enterprise platform default, not a bug in this repo - Enterprise clusters' control plane ACL defaults to `enabled: true` with nothing in the allowlist, unlike Standard clusters. Not something `00-Orchestration-script.sh` currently manages or warns about.

**Resolution:**
```bash
linode-cli lke cluster-acl-update <cluster-id> --acl.enabled true --acl.addresses.ipv4 <your-public-ip>/32
```
Allow a few minutes for the ACL change to propagate before retrying `kubectl` - it does not take effect instantly. Add every IP that needs access (CI runners, other operators' machines), not just your own.

---

## 19. Re-running `00-Orchestration-script.sh` against an already-working deployment tears everything down after an unrelated, transient failure

**Symptom:** you re-run `00-Orchestration-script.sh` against a cluster that already has a healthy deployment on it (e.g. to pick up a config change or a script edit), the script fails partway through on something unrelated and often transient - the confirmed case was `vlan-ip-controller`'s `/health` check reporting failure - and the script's `EXIT` trap then tears down **everything** it manages: etcd and its PVCs, both controllers, the Kyverno policy, every ConfigMap/Secret. A deployment that was working before the re-run is gone afterward, even though the thing that actually failed had nothing to do with most of what got deleted.

**Root cause (two compounding bugs, both fixed on `dev`):**
1. The health-check retry loop selected `LEADER_POD` **once**, outside the retry loop, with no `--field-selector=status.phase=Running` filter. During a rolling update this could select a pod that was already `Terminating` - `kubectl exec`/`curl` against it fails even though the *replacement* pod's `/health` was returning `200` the whole time. A real rollout-timing race produced a false-negative failure.
2. The `EXIT` trap called `cleanup()` unconditionally on any non-success exit, with no concept of whether the run was a first-time deploy (nothing of value exists yet, safe to tear down) or a re-run against an already-working cluster (tearing down destroys real, working state over an unrelated hiccup).

**Fix:**
- `LEADER_POD` is now re-selected **inside** the retry loop on every attempt, filtered with `--field-selector=status.phase=Running`, so a Terminating pod from an in-flight rollout is never targeted.
- A new `is_fresh_deploy()` check (sets `IS_FRESH_DEPLOY`) runs at the start of the script, checking whether `etcd`/`vlan-config-controller`/`vlan-ip-controller`/`vlan-manager` already exist. The raw `cleanup()` function itself stays unconditional (so the explicit `--cleanup` flag still always does a full teardown on request, regardless of what exists). A new `cleanup_on_unexpected_failure()` wrapper - now what the `EXIT` trap actually calls - only invokes `cleanup()` when **both** `DEPLOYMENT_SUCCESS` is not `"true"` **and** `IS_FRESH_DEPLOY` is `"true"`. A failed re-run against an existing deployment now just prints the error and leaves the cluster alone instead of tearing it down; a failed genuinely-first-time deploy still cleans up after itself as before.

**If you hit this on an older checkout:** pull `dev`, or manually check `trap` near the bottom of `00-Orchestration-script.sh` - it must read `trap cleanup_on_unexpected_failure EXIT`, not `trap cleanup EXIT`. Regression coverage for both halves of this fix (the gated wrapper vs. the unconditional `--cleanup` path) is in `tests/static/test_orchestration_script_safety.py`.

**If it already happened to you:** the node pools, VLAN interfaces, and etcd's underlying PersistentVolumes are not touched by `cleanup()`'s Kubernetes-level teardown as long as the PV `reclaimPolicy` is `Retain` (the default in this repo's StatefulSet manifest) - a deleted PVC leaves its PV in a `Released` state with data intact, recoverable by re-binding rather than re-provisioning from scratch. Re-running `00-Orchestration-script.sh` performs a fresh deploy against the surviving node pools; it does not automatically rebind a `Released` PV, so check `kubectl get pv` before assuming a clean re-deploy will just work if etcd data continuity matters to you.

---

## 20. Re-running `00-Orchestration-script.sh` fails with `The Job "vlan-ip-initializer" is invalid: spec.template: ... field is immutable`

**Symptom:** re-running `00-Orchestration-script.sh` against an already-deployed cluster prints a large JSON error ending in `field is immutable`, right around "Launching VLAN IP Initializer Job...". The script doesn't stop - it goes on to report `Initializer Job found` and `condition met` a moment later, and finishes with no other errors, making this easy to miss entirely.

**Cause:** a Kubernetes `Job`'s pod template (`spec.template`) cannot be changed after creation - unlike a Deployment/DaemonSet/StatefulSet, `kubectl apply` can never update an existing Job in place; the API server rejects the whole apply outright. `Apply_Initializer_Job()` used to `kubectl apply` the initializer Job unconditionally, with no check on the result. Every prior re-run happened to apply a byte-identical spec (a no-op as far as the API server's concerned), so this never surfaced - until this Job's spec actually changed between two runs on the same cluster for the first time (e.g. after adding the `LOG_LEVEL` env var). The apply's failure went unchecked, so the script proceeded to `kubectl wait`/report success against the **old, already-completed** Job instead of a fresh one - silently skipping the IP re-sync that run was supposed to do, with no visible failure.

**Fixed on `dev`:** `Apply_Initializer_Job()` now runs `kubectl delete job vlan-ip-initializer -n kube-system --ignore-not-found --wait=true` before every apply, guaranteeing a genuinely fresh Job (and a fresh run of `05-script-ip-list-initialize.sh`) every time, regardless of whether the spec actually changed.

**If you're on an older checkout:** `kubectl delete job vlan-ip-initializer -n kube-system --ignore-not-found` before re-running the script, or just pull `dev`.

---

## 21. LKE Standard: app-pool nodes never reach `vlan-ready=true` - `vlan-manager` keeps retrying the same node forever, and the node's `AGE` keeps resetting

**Symptom:** on an LKE **Standard** cluster specifically (not confirmed on Enterprise), app-pool nodes never pick up the `vlan-ready=true` label no matter how long you wait. `kubectl get nodes` shows the affected node's `AGE` is suspiciously low relative to when the cluster was actually created, and it keeps getting even lower across repeated checks - as if the node keeps restarting from scratch.

**Root cause (confirmed via Linode's own account event log, not a guess):** `linode-cli events list --json` shows, for the affected node, a repeating sequence of `linode_shutdown` -> **`linode_delete` -> `linode_create`** -> `disk_create` -> `linode_boot` - not a plain reboot. LKE Standard's own node-pool management is rebuilding the node from scratch (a full delete+recreate from the pool template, wiping any interface config just written to it) rather than just power-cycling it. The trigger appears to be **how long the node sits offline**: `serialized_shutdown()` in `02-script-vlan-attach.sh` had an unconditional `sleep 30` "to allow etcd leader stabilization" before every shutdown call, including on non-critical app-pool nodes that have no etcd on them at all - stacked with `vlan-config-controller`'s own offline-detection polling in `process_job()` afterward, and the instance's own real shutdown time, the total offline window was long enough to trip whatever internal threshold LKE Standard uses to decide a node has failed and needs rebuilding. A fast manual shutdown -> reconfigure -> reboot cycle (confirmed live, well under a minute total) on the same cluster did **not** trigger a rebuild - only the automation's slower cycle did. Each LKE-triggered rebuild produces a brand-new instance with zero custom interfaces, so `vlan-manager`'s next DaemonSet pod (fresh, since the node itself is fresh) sees VLAN still missing and tries again - an unbounded retry loop that never converges, confirmed live: 4 rebuild cycles in ~35 minutes on cluster 648300 before testing was paused.

**Fixed on `dev`:** the 30s sleep is now conditional on `IS_CRITICAL` - only critical nodes (hosting etcd/CoreDNS/`vlan-config-controller`) pay it; non-critical app-pool nodes shut down without the extra delay.

**Status: confirmed fixed, live-verified.** Both app-pool nodes on a real LKE Standard cluster reached `vlan-ready=true` with the clean `shutdown -> config_update -> boot` pattern and zero `linode_delete` events, on two separate clusters (one re-tested in place, one a fresh cluster created after this fix landed). If you hit this and the fix above doesn't fully resolve it for your account/region, the next thing to try is eliminating the separate "wait for offline, then config-update, then boot" round trip entirely in favor of updating the config while the instance is still running (Linode's API accepts a config update regardless of power state - only *applying* it requires a reboot) followed by a single `linode-cli linodes reboot` call, which is closer to what a human doing this by hand in Cloud Manager naturally does. That's a bigger change (touches the critical-node lock/quorum coordination too) and wasn't needed here - see git history/session notes before attempting it.

---

## 22. `vlan-ip-controller` pods explode into 100+ `Failed`/`ContainerStatusUnknown` objects during a fresh cluster's initial VLAN/VPC attach

**Symptom:** on a brand-new deploy (or any time multiple app-pool nodes go through VLAN/VPC attach at close to the same moment), `kubectl get pods -n kube-system -l app=vlan-ip-controller` returns well over a hundred pods, nearly all `Failed` or `ContainerStatusUnknown`, alongside the 3 real `Running` ones. The Deployment itself reports healthy (`3/3/3`) throughout - this is entirely garbage pod objects, not an actual outage - but it clutters `kubectl get pods` badly and represents real, if brief, API server load.

**Cause (confirmed live via pod `creationTimestamp`s):** `vlan-ip-controller`'s Deployment used to require `app-pool=true` nodeAffinity - the exact nodes `vlan-manager` shuts down and reboots as part of every VLAN/VPC attach. Nothing in `vlan-manager`'s non-critical (app-pool) shutdown path serializes across nodes - two nodes can and do call `linode-cli linodes shutdown` in the same second. When **every** app-pool node is down simultaneously, `vlan-ip-controller` has zero nodes it's allowed to schedule onto. Kubernetes has no built-in backoff for a ReplicaSet repeatedly failing to *create* new pods (container-level `CrashLoopBackOff` only throttles a container restarting inside an existing pod - these pods never started at all), so the ReplicaSet controller rapid-fired pod creation attempts - dozens within a single second in the confirmed incident - until app-pool nodes came back.

**Fixed on `dev`:** `vlan-ip-controller` is now pinned to `infra-pool` (`06-vlan-ip-controller-deployment.yaml`), the same protection `etcd`/`vlan-config-controller`/CoreDNS already have - infra-pool nodes are never touched by the VLAN/VPC attach cycle, so the zero-eligible-nodes condition can't happen. `post-migration-consolidate.sh` gained a new Step 3 to move it onto `vlan-ready` app-pool nodes once migration is safe, matching the other three components' pattern (see [Migration: Retiring infra-pool](DEPLOYMENT.md#migration-retiring-infra-pool)).

**If you already have a pile of these:** they're harmless garbage, safe to bulk-delete:
```bash
kubectl get pods -n kube-system -l app=vlan-ip-controller --field-selector=status.phase!=Running -o name | xargs kubectl delete -n kube-system
```

**If you're on an older checkout:** pull `dev`, or manually patch the Deployment's `nodeAffinity` from `app-pool: true` to `infra-pool: true` and `kubectl rollout restart deployment/vlan-ip-controller -n kube-system`.

---

## 23. On LKE Standard, `konnectivity-agent-autoscaler` sits `Pending` forever (`0/N nodes are available: N node(s) had untolerated taint(s)`) - and `post-migration-consolidate.sh`'s Step 7 doesn't catch it either

**Symptom:** `kubectl get deployment -n kube-system` shows `konnectivity-agent-autoscaler` (not `konnectivity-autoscaler`) with `0/1` ready, stuck `Pending` indefinitely - `kubectl describe` shows `FailedScheduling: 0/N nodes are available: N node(s) had untolerated taint(s)`. This can sit unnoticed for a long time since nothing else depends on it.

**Cause:** `auto_pin_lke_system_components()` (`00-Orchestration-script.sh`) and `post-migration-consolidate.sh`'s Step 6 both pin a hardcoded list of LKE-managed `kube-system` Deployments to whichever pool needs them, using a `kubectl get deployment <name> || continue` existence guard so the same list safely covers both cluster types. That guard only skips a name that genuinely doesn't exist - it can't detect "this component exists under a *different* name" - and confirmed live, **the konnectivity autoscaler's Deployment name is not consistent across cluster types**: `konnectivity-autoscaler` on LKE Enterprise (matches the hardcoded name, works fine), but `konnectivity-agent-autoscaler` on LKE Standard (doesn't match anything in the list, silently skipped, never pinned to either pool, and therefore has zero tolerations for either pool's permanent taint once one exists).

**Fixed on `dev`:** both lists now include both names explicitly - `konnectivity-autoscaler` **and** `konnectivity-agent-autoscaler` - so whichever one actually exists on a given cluster gets matched and pinned; the other is silently skipped by the same existence guard as always.

**If you already have this stuck:** patch it directly with the same shape the automation would have applied (adjust `infra-pool`/`vlan-ready` depending on whether this cluster has been through `post-migration-consolidate.sh` yet):
```bash
pin_infra deployment konnectivity-agent-autoscaler   # pin_infra: see #15 above
```

**Related gotcha found in the same live test:** `post-migration-consolidate.sh`'s Step 0 has an interactive `read -r -p "Continue anyway? [y/N]"` prompt for the case where fewer than 3 app-pool nodes are `vlan-ready=true` yet. Run non-interactively (e.g. backgrounded, or piped through `tee` with no TTY attached) with too few ready nodes, the script stops there silently - **and if you piped its output through `tee`, the reported exit code of the whole pipeline reflects `tee` (which always succeeds), not the script**, masking the fact that nothing actually ran. Always check the *log content* for `=== Consolidation complete. ===`, not just the reported exit code, when running this script non-interactively. Scale app-pool to at least 3 `vlan-ready=true` nodes first to avoid the prompt entirely - this is also a real functional requirement (etcd's pod anti-affinity needs 3 distinct nodes), not just a way to dodge the prompt.

---

## 24. A bare/standalone debug pod on an `infra-pool` node isn't flagged by `post-migration-consolidate.sh`'s Step 7 (or `check-infra-pool-safe-to-delete.sh`)

**Symptom:** you manually `kubectl run` a debug pod (or similar bare Pod with no owning controller) directly onto an `infra-pool` node while troubleshooting, forget to delete it, and neither Step 7's final check nor `check-infra-pool-safe-to-delete.sh` ever reports it - both say the pool is empty and safe to delete even though your debug pod is still sitting there.

**Cause:** both checks filtered on `select(any(.metadata.ownerReferences[]?; .kind != "DaemonSet"))` - read as "flag anything with at least one non-DaemonSet owner". `any` over an **empty** array is vacuously false, and a bare pod created directly (not via a Deployment/StatefulSet/Job/DaemonSet) has no `ownerReferences` at all - so it silently matched nothing and was treated the same as an actual DaemonSet pod. Confirmed live by intentionally creating exactly this kind of pod on an `infra-pool` node and watching both checks report "safe" with it still running there.

**Fixed on `dev`:** both now check "does this pod have zero `DaemonSet`-kind owners" (`select([.metadata.ownerReferences[]? | select(.kind == "DaemonSet")] | length == 0)`), which correctly flags a bare pod, a Deployment/StatefulSet/Job-owned pod, *and* still correctly skips a genuine DaemonSet pod. Re-verified live with the same reproduction: the fixed check correctly reported "NOT safe to delete" while the debug pod existed, and "safe" again immediately after deleting it.

**If you're on an older checkout:** don't trust either check blindly - also eyeball `kubectl get pods -A --field-selector spec.nodeName=<infra-pool-node>` yourself before deleting the pool, or pull `dev`.

---

## 25. `00-Orchestration-script.sh` fails applying the Kyverno VLAN gating policy with `failed calling webhook "validate-policy.kyverno.svc": ... dial tcp ...:443: i/o timeout`

**Symptom:** every Kyverno Deployment (`kyverno-admission-controller`, `kyverno-cleanup-controller`,
`kyverno-reports-controller`, etc.) reports `successfully rolled out`, Kyverno's CRDs are confirmed
available, and then applying `09-kyverno-vlan-ready-mutatingpolicy.yaml` (or the legacy
`09-kyverno-vlan-ready-policy.yaml` ClusterPolicy on an older Kyverno) fails outright:

```
Error from server (InternalError): error when creating "09-kyverno-vlan-ready-mutatingpolicy.yaml": Internal error occurred: failed calling webhook "validate-policy.kyverno.svc": failed to call webhook: Post "https://kyverno-svc.kyverno.svc:443/policyvalidate?timeout=10s": dial tcp <ip>:443: i/o timeout
```

On a fresh deploy this then triggers the script's own cleanup path (safe - see below), tearing down
everything it had just created this run and exiting.

**Cause:** `install_kyverno()` waits for every Kyverno Deployment's `rollout status` (pods Ready) and
then for the two CRDs to exist, but neither check confirms the `kyverno-svc` **Service** is actually
dialable yet. `install_kyverno()`'s own infra-pool pin (`kubectl patch deployment ... nodeSelector`)
triggers a rolling update on 4 of Kyverno's 5 Deployments on *every* run, and a Service's kube-proxy/
eBPF datapath (Cilium on LKE Enterprise, Calico on Standard) can lag a few seconds behind pod-Ready
right after a rollout - separately, Kyverno's own webhook server does cert/registration work after
process start that isn't reflected in the container's readiness probe either. Neither
`apply_kyverno_clusterpolicy()` nor `apply_kyverno_mutatingpolicy()` retried the `kubectl apply` call
itself, unlike the Kyverno *install manifest* step a few lines earlier in `install_kyverno()`, which
already retries exactly this class of transient failure 3 times.

**Is this destructive?** No, beyond the k8s objects this run itself created. `cleanup()`'s automatic
teardown only fires when `is_fresh_deploy()` was true at the very start of this run (checked once,
before this script touches anything - see that function's own comment) - it deletes only the
kube-system objects this project manages (etcd, both controllers, ConfigMaps/Secret, the Kyverno
policy itself), never Kyverno's own Deployments/CRDs and never any Linode-level infrastructure (no
node pool deletion, no Linode API calls). On a re-run against an already-working deployment
(`is_fresh_deploy()` false), cleanup is skipped entirely and the script just exits with the error.

**Fixed on `dev`:** `apply_kyverno_policy()` now calls a new `wait_for_kyverno_webhook_ready()` (polls
`kubectl get endpoints kyverno-svc -n kyverno` for ready addresses, up to 60s, non-fatal - a
best-effort check, not a guarantee) before dispatching to either policy-apply function, and both
`apply_kyverno_clusterpolicy()` and `apply_kyverno_mutatingpolicy()` now retry their `kubectl apply`
3 times with a 10s backoff, mirroring the install-manifest retry pattern already used above them in
`install_kyverno()`.

**If you're on an older checkout and hit this:** it's very likely transient - just re-run
`./00-Orchestration-script.sh` again. If it fails the same way repeatedly, check
`kubectl get endpoints kyverno-svc -n kyverno` (empty `subsets` means the Service genuinely has no
ready backend yet - wait and retry) and `kubectl get pods -n kyverno` for a Kyverno pod stuck
`CrashLoopBackOff`/`Pending` rather than assuming this is the same transient race.

---

## 26. A `/vlan-config/<linode_id>` job is `failed` with `interface change failed (instance booted on previous interfaces)` or `boot failed - instance offline`

**Symptom:** the node never reaches `vlan-ready=true`; the job in etcd (see `docs/ETCD-VLAN-CONFIG-DEBUG.md`) has `status: "failed"` and one of these `failure_reason` values.

**Cause:** `vlan-config-controller` checks the result of every Linode API call it makes while the node is powered off. (Older versions ignored the result of `config-update`/`boot` and marked the job `completed` either way.)
- `interface change failed ...`: the interface change was rejected, or it reported success but the change is not on the node afterwards (`verification failed: ...` - every change is re-read from the raw Linode API, for configuration profiles as well as Linode Interfaces), e.g. `interface-add (vlan) failed: ...`, a node that already has 3 Linode Interfaces, or a VLAN on the same label with a different address. The controller **still booted the node** on its previous interfaces, so the node is back but has no VLAN. The rest of the reason is the Linode API's own message.
- `boot failed - instance offline`: every boot attempt (`BOOT_RETRIES`, default 5) failed. **The node is powered off.** Boot it yourself: `linode-cli linodes boot <linode_id>`.

**Fix:** fix the cause shown in the reason, then restart that node's `vlan-manager` pod (`kubectl delete pod -n kube-system <vlan-manager pod on that node>`). It writes a new job if the VLAN is still missing.

---

## 27. The controller logs `Found a stale 'processing' job ... Recovering`

**Symptom:** a `vlan-config-controller` log line like the above, usually after a controller pod was killed or rescheduled.

**Cause:** a job was left in `processing` because the replica working on it died mid-job. Before this was handled, such a node could stay powered off forever, because the controller only picked up `pending` jobs. A `processing` job older than `STALE_PROCESSING_SECONDS` (default `2 x JOB_WAIT_TIMEOUT_SECONDS + 300`) is now recovered:
- node offline: the change is applied again (idempotent: an interface already present is skipped) and the node is booted;
- node running: the job is marked `failed` (`failure_code: offline_timeout`) and the node is not touched. `vlan-manager` on that node re-checks and resubmits if the VLAN is still missing. If the node powers off shortly afterwards anyway (see #31), the job is resumed instead of leaving the node off.

Jobs written by older versions have no `processing_at` field and are never recovered automatically (their age is unknown).

**Action:** none needed; this entry is informational.

---

## 28. `vlan-ip-reconciler` logs `Linode VLAN-attachment scan failed or was incomplete` or `Linode reports zero VLAN attachments ... Refusing to treat any of them as orphaned`

**Cause:** these are safety stops. The reconciler releases an IP only when Linode does not show it attached anywhere, so a scan that missed attachments would release IPs that are in use, and those could then be handed to a second node (a duplicate IP). It now:
- reads both interface models (configuration profiles and Linode Interfaces) and every page of the instance list;
- stops without changing anything if any Linode API call fails;
- stops without changing anything if Linode shows zero VLAN attachments in the region while etcd tracks allocated IPs.

**Action:** a one-off scan failure fixes itself on the next run (every 15 minutes). If it keeps happening, check the Linode token's scopes (Linodes read access is required) and the CronJob's logs. If every node really was deleted, release the IPs by hand with `vlan-ip-controller`'s `/release` endpoint.

---

## 29. `vlan-manager` logs `VLAN IP ... is on no OS interface. NOT rebooting automatically`, or requests a single reboot

**Cause:** Linode shows a VLAN interface on the node, but no OS interface carries its address. `vlan-manager` no longer guesses an interface name (`eth1`/`eth2`), because the name is used to flush IPv6 state, add routes and install `iptables` rules. It acts as follows:
- a pending/processing job exists: wait for the controller;
- the node is already `vlan-ready=true` (workloads may be running): do nothing automatically and log an ERROR;
- the node is not ready yet (no app pods can be on it): request one Linode reboot, at most once per `VLAN_RECONCILE_REBOOT_MIN_INTERVAL` seconds (default 1800), recorded in the node annotation `lke-private-network.linode.com/vlan-reconcile-reboot-at`.

**Fix:** check the node's interfaces (`kubectl debug node/<node> -it --image=busybox -- ip -o -4 addr`) against the Linode API (`linode-cli linodes interfaces-list <id>` or `config-view`). A reboot that doesn't fix it usually means the guest's network configuration is broken.

---

## 30. `vlan-ip-controller` `/allocate` returns `503 Linode VLAN-IP scan incomplete, retry later`

**Cause:** before allocating, `vlan-ip-controller` scans every Linode in the region for VLAN IPs already in use (both interface models), so it never hands out an address that is attached to an instance its etcd doesn't know about (another cluster on the same VLAN, a NAT gateway, a manually attached instance). If any part of that scan fails, it refuses to allocate rather than allocate from partial data. `03-script-ip-allocate.sh` retries.

**Action:** transient Linode API errors resolve themselves. If it persists, check the token in `vlan-manager-secrets` and the `vlan-ip-controller` logs.

---

## 31. A job is `failed` with `timeout waiting for offline`, or the controller logs `Found an offline-timeout job ... whose instance is now offline - recovering`

**Cause:** the controller waited `JOB_WAIT_TIMEOUT_SECONDS` (default 300) for `vlan-manager` to power the node off, gave up, and made no change (`failure_code: offline_timeout`). Usually `serialized_shutdown` on a critical node (etcd/CoreDNS/controller host) was still waiting for its reboot lock or etcd quorum. Previously, if that shutdown then went through, the node stayed **powered off with nothing to boot it**. Now, if the instance is seen offline within `OFFLINE_TIMEOUT_RECOVERY_SECONDS` (default = `STALE_PROCESSING_SECONDS`) of the failure, the controller applies the job (idempotently) and boots the node. The Linode API is checked at most once per `OFFLINE_TIMEOUT_CHECK_INTERVAL` (default 30s) per job.

**Note:** inside that window, a node in this state that someone powers off by hand is booted back, with its pending interface change applied.

**Action:** none if the recovery log line appears. If the node is running and the job stays failed, `vlan-manager` resubmits on its next run.

---

## 32. `vlan-manager` logs `The controller is waiting for Linode ... to power off, but it is still running` or `The controller is processing a job ... waiting for it to finish`

**Cause:** the controller marks a job `processing` the moment it picks it up, before the node is offline, with `phase: "awaiting_offline"`; it sets `phase: "applying"` once the node is offline. If `vlan-manager` restarts between writing the job and powering off:
- `pending`, or `processing` + `awaiting_offline`: it finishes that cycle with the **existing** job (requests the shutdown unless the node is already `shutting_down`/`offline`). It never allocates a second IP or writes a second job.
- `processing` + any other phase (or none, for a job claimed by an older controller): it waits in place, polling every `IN_FLIGHT_POLL_SECONDS` (15) for up to `IN_FLIGHT_WAIT_SECONDS` (900), then exits so the pod restarts.

An earlier version treated every `processing` job as "wait". That deadlocked: nothing powered the node off, the job timed out, and the container crash-looped (seen live on LKE Standard).

**Action:** none; this entry is informational.

---

## 33. `vlan-ip-reconciler` logs `Duplicate VLAN IP: <ip> on VLAN <label> (linodes <a>,<b>)`

**Cause:** two Linodes on the same VLAN were given the same address. The usual cause is **two clusters sharing one VLAN with overlapping `SUBNET` ranges, onboarding nodes at the same time.** Each cluster's `vlan-ip-controller` keeps its allocations in its own etcd. Its view of other clusters comes only from the Linode API, and an IP appears there only once its interface is attached, 1-3 minutes after allocation. Inside that window both clusters can pick the same free address. Found live: two LKE Standard clusters deployed together on one VLAN with the same `SUBNET` got the same three IPs. Deploying one cluster after the other narrows the window but does not close it; later scale-ups or node recycles can still race.

**Action:**
1. **Prevent it:** give every cluster on a shared VLAN a **disjoint** `SUBNET` (its allocation pool), and set `VLAN_CIDR` to the VLAN's full range on all of them so every node still gets the full prefix. Example for two clusters on `10.74.0.0/24`: cluster A `SUBNET: "10.74.0.0/25"`, cluster B `SUBNET: "10.74.0.128/25"`, both `VLAN_CIDR: "10.74.0.0/24"`. Verified live: with this split, a 3 -> 6 scale-up on one cluster and a full pool recycle on the other at the same time produced no duplicates.
2. **Fix an existing duplicate:** set the disjoint `SUBNET`/`VLAN_CIDR` above (ConfigMap, then `kubectl rollout restart deploy/vlan-ip-controller -n kube-system`), then recycle the affected nodes of one cluster (`linode-cli lke node-recycle <cluster> <node>`). The replacement nodes are allocated from the new pool, and the reconciler releases the old addresses after its confirmation window.

The reconciler only reports duplicates; it never changes or releases a duplicated address.

---

## 34. The controller logs `Shutting down: handed job ... back to pending (nothing applied yet) for the other replica.`

**Cause:** a `vlan-config-controller` pod was stopped (rollout, eviction, `kubectl delete`) while it held a job that had not reached the node yet (`phase: "awaiting_offline"`). It returns that job to `pending`, and the other replica picks it up within seconds. Jobs already in `phase: "applying"` are left as they are and recovered by the stale-job path (#27).

Before this, the job stayed `processing` until `STALE_PROCESSING_SECONDS` (15 min by default) while vlan-manager had already powered the node off. Measured live: 15 min offline with the old behavior, about 45 s with hand-back. The controller container now `exec`s its script so it actually receives SIGTERM (bash as PID 1 ignores it, so the old cleanup trap never ran). **This needs the updated `10-vlan-config-controller.yaml` applied, not only the updated scripts.**

Related: the controller now starts newly written jobs while earlier ones are still running (up to `MAX_CONCURRENT_JOBS`). It used to wait for a whole batch to finish before polling again, so during a staggered scale-up the 2nd/3rd node of a pool sat powered off with a `pending` job for minutes.

**Action:** none; this entry is informational.

---

## 35. The controller logs `Job /vlan-config/<id> is 'processing' with no processing_at (claimed by a controller older than v1.0.3 ...)`

**Cause:** the job was claimed by a `vlan-config-controller` from before v1.0.3, and that controller was replaced (usually by the upgrade itself) before it finished. Older controllers did not record when they claimed a job, so nothing could ever recover it: vlan-manager on that node waits on a `processing` job, and if the old controller had already seen the node power off, the node stayed powered off. Found live upgrading v1.0.2 to a newer release during a scale-up (both an LKE Standard and an LKE Enterprise cluster).

The controller now records the current time on such a job. If nothing finishes it within `STALE_PROCESSING_SECONDS` (15 min by default), the normal stale-job recovery takes over: a powered-off node gets its interface change and is booted, a running node's job is marked `failed` and vlan-manager re-checks the node (never powered off by the controller). The wait is longer than an old controller could still be working on the job, so the two never act on it at the same time.

**Action:** none; the affected node finishes onboarding about 15 minutes later. To avoid the delay, upgrade when no node is mid-onboarding (see [Upgrading to a new release](DAY2-OPERATIONS.md#upgrading-to-a-new-release)).

---

## 36. vlan-manager logs `Node ... still has the node.cluster.x-k8s.io/uninitialized taint ... waiting before any shutdown`, or an LKE Enterprise node keeps that taint forever

**Cause:** LKE Enterprise provisions nodes through Cluster API. A new node registers with the taint `node.cluster.x-k8s.io/uninitialized`, which Cluster API removes once it has linked the node to its Machine, normally within seconds. If the node is powered off before that link exists, Cluster API never completes it. Found live during an autoscaler scale-up of 6 nodes: 2 nodes shut down about 2 minutes after registering, still unlinked, kept the taint permanently. No workload could schedule there, LKE's pool listed them `not_ready` with no instance, and the cluster autoscaler counted them unregistered.

vlan-manager now waits for that taint to disappear before any step that powers the node off (it checks only nodes that are not yet `vlan-ready`; LKE Standard nodes never carry the taint). The INFO line at the start of the wait is normal. A WARN every 10 minutes means Cluster API is not finishing the node on its own.

**Action:**
- INFO only: none.
- A node stuck with the taint for a long time (with or without the WARN): it will not recover by itself. Recycle it through LKE: `LINODE_CLI_API_VERSION=v4beta linode-cli lke node-recycle <cluster-id> <node-id>`. Verified live: this removes the node object, its LKE record and its Linode instance, and the pool brings up a fresh node. (`lke node-delete` returned HTTP 500 for such a node in testing.) `vlan-ip-reconciler` releases the old node's VLAN IP afterwards.

---

## 37. IP_ALLOCATOR=ipam: new nodes do not get a VLAN IP (vlan-ip-controller logs `IPAM ...`)

`vlan-ip-controller` logs one line per claim. Map the message to the cause:

| Log / HTTP | Cause | Action |
|---|---|---|
| `IP_ALLOCATOR=ipam but these are not set: ...` (500) | Missing `IPAM_URL`, `IPAM_API_TOKEN`, `LKE_CLUSTER_ID` or the network label | Fill the ConfigMap / `00-vlan-manager-ipam-secret.yaml`, re-run the orchestration script. |
| `IPAM unreachable, retry later: no IPAM address reachable (...)` (503, retried) | No `IPAM_URL` address can be connected to from where the controller runs, or the IPAM is down | See which addresses work from each pod: `kubectl exec -n kube-system <vlan-ip-controller pod> -- curl -s localhost:8080/api/v1/ipam/paths`. **Before migration** (controller on infra-pool) the VLAN address is expected to fail; LKE-E needs the VPC address to work, LKE Standard the `https://` one - check the IPAM's Cloud Firewall allows 443 from the infra-pool nodes' current public IPs (re-run `00-Orchestration-script.sh` to print them; they change when a node is recycled). **After migration** the VLAN address should work: check the IPAM listens on its VLAN IP and its firewalls allow the VLAN range; if the IPAM is in another region, the nodes need a `ROUTE_LIST` route to it via your VPN gateway (`post-migration-consolidate.sh` prints it). VPC path, cluster in another subnet: the IPAM host must route that subnet via its VPC gateway (`ip route get <node VPC IP>` on the IPAM host must not say `dev eth0`; see DEPLOYMENT "Using an external VLAN IPAM"). New nodes wait meanwhile; none is powered off. |
| `IPAM certificate changed: expected IPAM_TLS_FINGERPRINT sha256:..., the server presents sha256:...` | The certificate at that `https://` address is not the pinned one: the IPAM's certificate was replaced (by hand, or the IPAM server was rebuilt after a disaster), the fingerprint was mistyped, or something else answers on that address. `TLS check failed (certificate not trusted ...)` means `IPAM_TLS_FINGERPRINT` is not set for a self-signed IPAM | On the IPAM: `openssl x509 -in <IPAM_TLS_CERT> -outform der \| sha256sum`; set `IPAM_TLS_FINGERPRINT: "sha256:<that hex>"` and re-run the orchestration script. Never work around it by switching to `http://`. |
| `IPAM_URL: ... is plain HTTP to a public address` (500) | An `http://` entry points at a public IP: the token would cross the internet in clear | Use the IPAM's `https://` listener with `IPAM_TLS_FINGERPRINT`. |
| `IPAM rejected the token` (500) | Wrong token or a role below operator | Create an `operator` user in the IPAM, update the Secret file, re-run the script. |
| `... is not registered in IPAM` (500) | No IPAM network with that label in that region | Register it (label = `VLAN_LABEL` or `IPAM_NETWORK_LABEL`). |
| `IPAM requires approval` (503) | The network has approvals on, or the token is a requester | Turn approvals off for the network / use an operator token. |
| `IPAM network <label> (<region>) is full` (409) | No free address left in the IPAM network | Not a configuration error: free stale addresses in the IPAM, or add addresses to the network. |
| `IPAM refused the claim (HTTP 409)` | That Linode already holds a different IP in the network, or another conflict | Check the network in the IPAM UI; free stale addresses there. |
| `needs the requesting node's linode_id` (400) | A vlan-manager pod still running pre-IPAM scripts | Re-run the orchestration script (it restarts vlan-manager when scripts changed). |

**Deleted nodes' IPs are not freed.** The IPAM frees them from Linode delete events within about 5-10 minutes, and `vlan-ip-reconciler` releases this cluster's claims whose Linode is gone after about 15-30 minutes (`docs/DEPLOYMENT.md`, "How IPs are released"). If addresses of deleted Linodes pile up:

- Reconciler log (`kubectl logs -n kube-system job/<latest vlan-ip-reconciler job>`): the line `IPAM release backstop: {...}` lists `candidates` (waiting for their second sighting), `unknown` (Linode answered something other than 200/404 - check the Linode token in `vlan-manager-secrets`), `release_failed` (the IPAM refused - check the operator token) and `capped` (more than `MAX_AUTO_RELEASE_PER_RUN` at once: nothing released on purpose; investigate, then raise the cap for one run if they are really gone).
- IPAM side: `journalctl -u vlan-ipam-events` shows `N relevant event(s), M still running` per poll. Builds without the release-on-delete fix never free LKE deletions (their events are still "scheduled" when first seen); upgrade the IPAM. Addresses imported before the switch (no `lke-<cluster>-` key) are freed only by the IPAM.
- `IPAM_RELEASE_ON_DELETE=0` in the IPAM, or sticky IPs, keep addresses on purpose.

---

## 38. With a NAT gateway: `csi-linode-node` crash-loops with `failed to get node metadata`, volumes do not attach or detach on a node

**Cause:** the node's default route goes via a VLAN gateway, so the Linode metadata service
(`169.254.169.254`) is routed to that gateway, which cannot answer for the node. The CSI node plugin
needs the metadata service when it starts; pods started before the route changed keep running, so the
problem appears only after a restart (an etcd member stays `Terminating` because its volume never
detaches). `vlan-manager` pins `169.254.169.254/32` via the node's public gateway whenever it manages
the NAT default route; older versions and default routes changed by other tools do not.

**Check:** `ip route get 169.254.169.254` on the node must not name the VLAN interface.

**Fix:** restart `vlan-manager` on the node (current version pins the route), or by hand:
`ip route replace 169.254.169.254/32 via <node public gateway> dev <public interface>`, then delete the
crash-looping `csi-linode-node` pod.

## General debugging commands

Useful starting points for anything not covered by a specific entry above:
```bash
# All pods and their status
kubectl get pods -n kube-system

# Logs for a specific pod
kubectl logs -f pod/<pod-name> -n kube-system

# Full details on a specific pod, including events
kubectl describe pod <pod-name> -n kube-system

# Confirm linode-cli itself is configured and working
linode-cli linodes list
```

---

## Need more help?

If an issue persists after working through the relevant entry above, collect the pod logs and `kubectl describe` output for the affected component and reach out with those attached — see the [README](../README.md#support) for contact details.
