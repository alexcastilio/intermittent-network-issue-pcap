# Intermittent Network Failure Capture for Kubernetes

Trigger a packet capture **only when an intermittent failure actually happens**, without
storing terabytes of traffic. A probe DaemonSet curls the Kubernetes API every few seconds;
when it fails, it flips a cluster-wide trigger and a node-level `tcpdump` ring buffer freezes
itself so the packets around the failure are preserved on every node.

## How it works

The problem with "start tcpdump after we see the error" is timing: by the time `curl`
reports a timeout, the interesting packets have already gone by. So instead we run a
**continuous, size-bounded ring buffer** and **freeze it** the moment a failure is detected.

```
┌──────────────────────────────┐         ┌──────────────────────────────────────────┐
│ Probe DaemonSet              │  PATCH  │ ConfigMap: capture-trigger                │
│ (curl-k8s-api, pod netns)    │ ──────▶ │   triggered: "false" → "true"             │
│ curls API every 5s           │  (via   │                                            │
│ on failure → flip trigger    │  apiIP) └──────────────────────────────────────────┘
└──────────────────────────────┘                         ▲ poll every 2s
                                                          │
┌──────────────────────────────────────────────────────────────────────────────────┐
│ Capture DaemonSet (tcpdump, hostNetwork, -i any) — ONE PER NODE                    │
│ continuous ring buffer (10 x 50MB ≈ 500MB max) → on trigger: +60s then freeze      │
└──────────────────────────────────────────────────────────────────────────────────┘
```

Key design choices:

- **Ring buffer (`-W 10 -C 50`)** caps disk at ~500 MB per node; oldest packets roll off
  until the failure freezes the buffer. The packets *before* the failure are preserved.
- **Capture on every node, in the host network namespace, with `-i any`.** This captures
  the node uplink (`eth0`) **and** every pod veth on that node. You get both ends of the
  connection — the client pod side and the CoreDNS side — without targeting individual
  CoreDNS pods. Works no matter how many CoreDNS replicas exist or where they are scheduled.
- **The trigger is set via the apiserver ClusterIP (`KUBERNETES_SERVICE_HOST`), not DNS.**
  Since the failure being investigated is often a DNS outage, the probe must not depend on
  DNS to raise the alarm. The ClusterIP is an environment variable, so no resolution is needed.
- **BPF filter `port 53 or port 443 or port 6443`** keeps only DNS and apiserver traffic,
  dramatically reducing capture size.

## Components (all in `debug-network-capture.yaml`)

| Resource | Purpose |
| --- | --- |
| `Namespace debug-network` | Isolates everything. |
| `ServiceAccount` + `Role` + `RoleBinding` | Lets pods `get`/`patch` the trigger ConfigMap. |
| `ConfigMap capture-trigger` | Cluster-wide trigger flag (`triggered: "true"/"false"`). |
| `DaemonSet debug-capture` | Node-level `tcpdump` ring buffer; freezes on trigger. |
| `DaemonSet debug-network` | The curl probe; flips the trigger on failure. |

## Prerequisites

- `kubectl` access with permission to create the resources above (RBAC, DaemonSets).
- The cluster must allow **privileged** + **hostNetwork** pods (the capture DaemonSet needs
  them to sniff in the host network namespace). If a PodSecurity admission policy blocks this,
  label the namespace to allow it, e.g.:
  ```bash
  kubectl label ns debug-network \
    pod-security.kubernetes.io/enforce=privileged --overwrite
  ```
- Outbound pull access to the images `buildpack-deps:bookworm-curl` and `nicolaka/netshoot`.

## Running the investigation

> **Private clusters (e.g. private AKS):** if the API server has no public endpoint, run
> every `kubectl` command below through `az aks command invoke`, which executes inside the
> cluster. Upload the manifest with `--file`. Example:
> ```bash
> az aks command invoke -g <rg> -n <cluster> \
>   --command "kubectl apply -f debug-network-capture.yaml" \
>   --file debug-network-capture.yaml
> az aks command invoke -g <rg> -n <cluster> \
>   --command "kubectl -n debug-network get pods -o wide"
> ```

1. **Deploy everything:**
   ```bash
   kubectl apply -f debug-network-capture.yaml
   kubectl -n debug-network rollout status ds/debug-capture
   kubectl -n debug-network rollout status ds/debug-network
   ```

2. **Confirm both DaemonSets are running on every node:**
   ```bash
   kubectl -n debug-network get pods -o wide
   ```

3. **Leave it running.** The probe curls `https://kubernetes.default/api` every 5s. When the
   intermittent failure hits, you'll see an error in the probe logs and the trigger will flip:
   ```bash
   kubectl -n debug-network logs -l app=debug-network --prefix --tail=20 | grep ERROR
   kubectl -n debug-network get cm capture-trigger -o jsonpath='{.data}'; echo
   ```
   Once triggered, every capture pod captures for **60 more seconds**, then **freezes** and
   holds its pcap files.

4. **Confirm the captures froze:**
   ```bash
   kubectl -n debug-network logs -l app=debug-capture --prefix --tail=5
   # look for: "[CAPTURE] frozen on <node>:"
   ```

5. **Retrieve the pcaps** (do this for each node of interest — at least the node that fired
   the trigger and the node(s) running CoreDNS):
   ```bash
   for POD in $(kubectl -n debug-network get pod -l app=debug-capture -o name); do
     NAME=${POD##*/}
     mkdir -p ./caps/$NAME
     kubectl -n debug-network cp $NAME:/captures ./caps/$NAME -c tcpdump
   done
   ```
   Files are named `ring-<node>.pcap0`, `ring-<node>.pcap1`, ... (the ring buffer slices).

6. **Analyse**, correlating both ends around the trigger timestamp
   (`kubectl -n debug-network get cm capture-trigger -o jsonpath='{.data.triggeredAt}'`):
   ```bash
   tcpdump -nr ./caps/<pod>/ring-<node>.pcap0 'port 53'   # DNS query/response (CoreDNS side)
   tcpdump -nr ./caps/<pod>/ring-<node>.pcap0 'port 443'  # apiserver connection (client side)
   # or open in Wireshark
   ```
   This tells you whether DNS queries leave the node, reach CoreDNS, and whether replies
   come back during the failure window.

## Testing it before the long run

Validate the whole pipeline in a couple of minutes instead of waiting days for a real failure.

### Option A — end-to-end test (recommended)

Force the probe to fail immediately in a way that exercises a **real CoreDNS lookup** and a
**connection attempt**, by pointing it at a closed port on the API service:

```bash
kubectl apply -f debug-network-capture.yaml
kubectl -n debug-network rollout status ds/debug-capture ds/debug-network

# DNS resolves via CoreDNS, then the TCP connect times out → curl exit 28
kubectl -n debug-network set env ds/debug-network TARGET_URL=https://kubernetes.default:9999/
```

Within ~10s the probe logs an error and flips the trigger; capture pods capture 60s more and
freeze. Verify all three properties:

```bash
# 1) trigger fired
kubectl -n debug-network get cm capture-trigger -o jsonpath='{.data}'; echo

# 2) capture pods froze
kubectl -n debug-network logs -l app=debug-capture --tail=3 --prefix

# 3) inspect a pcap in place and confirm BOTH ends are present.
#    Note: the BPF filter keeps only 53/443/6443, so the :9999 connect SYNs are
#    intentionally NOT captured. We validate the DNS lookup (CoreDNS side) and the
#    apiserver traffic on 443 (the trigger PATCH / poll calls ride this connection).
POD=$(kubectl -n debug-network get pod -l app=debug-capture -o name | head -1)
F=$(kubectl -n debug-network exec ${POD##*/} -c tcpdump -- sh -c 'ls /captures/ring-*.pcap0' | head -1)
kubectl -n debug-network exec ${POD##*/} -c tcpdump -- tcpdump -nr "$F" 'port 53'     | head  # CoreDNS query/response (server end)
kubectl -n debug-network exec ${POD##*/} -c tcpdump -- tcpdump -nr "$F" 'tcp port 443' | head  # client <-> apiserver
```

Seeing the **port-53 exchange** (an `A?`/`AAAA?` query to the CoreDNS pod IP, captured on
both the host `eth0` and the pod veth) and the **port-443** client/apiserver traffic proves:
the ring buffer works, the trigger fires cluster-wide, and both ends are captured at the node
level. For a **real** investigation the probe targets the API on 443, which the filter keeps —
so the actual failing connection *is* captured.

### Option B — quick sanity check (no probe failure needed)

Flip the flag manually and confirm every node's capture freezes:

```bash
kubectl -n debug-network patch cm capture-trigger --type merge -p '{"data":{"triggered":"true"}}'
kubectl -n debug-network logs -l app=debug-capture --tail=3 --prefix   # expect "frozen"
```

### Re-arm after a test

The capture pods freeze permanently on the first trigger (by design, to catch the first real
event). To run again, reset the flag, restart the capture DaemonSet, and restore the probe URL:

```bash
kubectl -n debug-network patch cm capture-trigger --type merge -p '{"data":{"triggered":"false"}}'
kubectl -n debug-network rollout restart ds/debug-capture
kubectl -n debug-network set env ds/debug-network TARGET_URL=https://kubernetes.default/api
```

## Tuning

| Want to... | Change |
| --- | --- |
| Capture longer after the failure | `sleep 60` in the capture container script |
| Use less / more disk | `-W` (file count) and `-C` (MB per file) in the `tcpdump` command |
| Capture only DNS | Set the BPF filter to `port 53` |
| Reduce per-packet size | Replace `-s 0` with e.g. `-s 128` (headers only) |
| Persist pcaps across pod restarts | Already uses a `hostPath` at `/var/log/debug-capture` on each node |
| Catch repeated events | Convert the capture loop to reset the flag and relaunch `tcpdump` instead of `sleep infinity` |

## Cleanup

```bash
kubectl delete -f debug-network-capture.yaml
# Optionally remove the pcap files left on each node under /var/log/debug-capture
```

## Notes and caveats

- On **overlay CNIs** (VXLAN/IPIP), the copy of the packet on the physical `eth0` may be
  **encapsulated**. `-i any` also captures the decapsulated copy on the `cni*/veth`
  interfaces, so you still get readable DNS. Add the overlay port (e.g. `8472`) to the BPF
  filter if you want to inspect the encapsulated frames too.
- `hostNetwork: true` means the capture pods share the node's network stack. This is required
  for host-level capture; it does **not** change the probe pods, which stay on the normal pod
  network to faithfully reproduce the customer's workload path.
- The probe keeps `--max-time 2` so each attempt fails fast and matches the observed customer
  errors (curl exit code 28).

