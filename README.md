# Intermittent Network Failure Capture for Kubernetes

Capture bounded packet windows around intermittent Kubernetes API failures without keeping an
unbounded packet trace. The repository deploys one probe and one capture pod per node. Capture
coordination is node-local and requires no custom RBAC.

## How it works

`debug-network-capture.yaml` creates two DaemonSets in `debug-network`:

- `debug-network` probes `https://kubernetes.default/api` every five seconds from the pod
  network namespace.
- `debug-capture` runs privileged, host-networked `tcpdump -i any` with a rolling
  `5 x 50 MB` ring under the node hostPath `/var/log/debug-capture`.

On the first failed probe in an outage, the probe writes `trigger-<node>` to the shared
hostPath. Repeated failures remain part of that outage and do not produce more captures. The
probe re-arms only after a successful request, so a later outage produces a new event.

For each event, the capture pod:

1. Continues capturing for `POST_EVENT_SECONDS` (60 by default).
2. Briefly pauses tcpdump and copies stable ring slices into an event snapshot.
3. Immediately resumes tcpdump.
4. Uses `mergecap` and `editcap` to retain `PRE_EVENT_SECONDS` before the event through
   `POST_EVENT_SECONDS` after it.

The default BPF filter is `port 53 or port 443 or port 6443`, capturing DNS and Kubernetes API
traffic while limiting disk use. Triggers are local to each node; there is no cluster-wide
ConfigMap fan-out.

## Repository files

| File | Purpose |
| --- | --- |
| `debug-network-capture.yaml` | Canonical probe and continuous multi-event capture deployment |
| `download-pcaps.sh` | Downloads capture data from every capture pod to `./pcaps/` |
| `cleanup-captures.yaml` | Destructively clears `/var/log/debug-capture` on every node |

## Prerequisites

- Permission to create a namespace and DaemonSets.
- Admission policy allowing privileged, host-networked pods and hostPath volumes.
- Pull access to `buildpack-deps:bookworm-curl`, `nicolaka/netshoot`, and, for cleanup,
  `busybox`.
- `kubectl`; local `tcpdump` or Wireshark is useful for analysis.

If Pod Security admission blocks the capture pod:

```bash
kubectl label ns debug-network \
  pod-security.kubernetes.io/enforce=privileged --overwrite
```

## Deploy

```bash
kubectl apply -f debug-network-capture.yaml
kubectl -n debug-network rollout status ds/debug-capture
kubectl -n debug-network rollout status ds/debug-network
kubectl -n debug-network get pods -o wide
```

For a private cluster, run the same commands from a host with cluster API access or through
the provider's in-cluster command facility.

## Monitor and retrieve captures

Probe logs show outage starts and recovery:

```bash
kubectl -n debug-network logs -l app=debug-network --prefix --tail=50
kubectl -n debug-network logs -l app=debug-capture --prefix --tail=50
```

Download every node's current ring, completed event folders, and metadata:

```bash
./download-pcaps.sh
```

Output is grouped by capture pod:

```text
pcaps/<pod>/
├── ring-<node>.pcap0 ...
└── error-<event-id>-<node>/
    ├── window-<node>.pcap
    └── metadata.txt
```

`metadata.txt` records the event identifier, node, event time, requested UTC window, trigger
details, and extraction status. A successful event has `status=complete`. If merge or trim
fails, the folder retains raw or untrimmed data and the relevant error output instead of
presenting it as a successful window.

Example analysis:

```bash
tcpdump -nr ./pcaps/<pod>/error-<event-id>-<node>/window-<node>.pcap 'port 53'
tcpdump -nr ./pcaps/<pod>/error-<event-id>-<node>/window-<node>.pcap 'port 443 or port 6443'
```

## Test the pipeline

Point the probe at a closed API service port to force an outage after a real DNS lookup:

```bash
kubectl -n debug-network set env ds/debug-network \
  TARGET_URL=https://kubernetes.default:9999/
kubectl -n debug-network rollout status ds/debug-network
```

Wait at least 70 seconds, then inspect capture logs and event folders:

```bash
kubectl -n debug-network logs -l app=debug-capture --prefix --tail=20
POD=$(kubectl -n debug-network get pod -l app=debug-capture -o jsonpath='{.items[0].metadata.name}')
kubectl -n debug-network exec "$POD" -c tcpdump -- ls -la /captures
```

Restore the normal URL. The first successful probe logs recovery and re-arms the next outage:

```bash
kubectl -n debug-network set env ds/debug-network \
  TARGET_URL=https://kubernetes.default/api
```

Port 9999 is intentionally outside the capture filter; this test validates DNS, triggering,
and extraction. Real API failures on ports 443 or 6443 are included in the event window.

## Tuning

| Goal | Setting |
| --- | --- |
| Keep more or less history | Change tcpdump `-W` file count or `-C` MB per file |
| Change the event window | Set `PRE_EVENT_SECONDS` and `POST_EVENT_SECONDS` |
| Capture only DNS | Change the BPF filter to `port 53` |
| Store shorter packet payloads | Replace `-s 0` with a smaller snapshot length |

The ring bounds live capture data, but completed event folders accumulate until explicitly
cleaned. Under heavy traffic, the 250 MB ring may contain less than the requested pre-event
duration.

## Cleanup

Stop capture before deleting node data:

```bash
kubectl delete -f debug-network-capture.yaml
kubectl apply -f cleanup-captures.yaml
kubectl -n pcap logs -l app=debug-capture-cleanup --prefix
```

After every node logs `[CLEANUP] done`, remove the cleanup DaemonSet and its namespace:

```bash
kubectl delete -f cleanup-captures.yaml
```

`cleanup-captures.yaml` deletes **everything** under `/var/log/debug-capture` on every
scheduled node. Do not run it concurrently with the capture DaemonSet.

## Caveats

- Capture requires privileged host access and should be deployed only for controlled
  diagnostics.
- On overlay CNIs, physical-interface traffic may be encapsulated. `-i any` also sees
  decapsulated traffic on CNI and veth interfaces.
- Capture is node-local. An outage observed by one probe creates an event only on that node.
- A probe pod restart during an ongoing outage normally preserves its hostPath outage latch;
  a successful probe clears stale latches.
