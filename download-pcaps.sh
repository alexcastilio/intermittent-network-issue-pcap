#!/bin/sh
# Download all pcaps captured by the debug-capture DaemonSet.
# Each capture pod stores event windows under /captures/error-<event-id>-<node>/
# (hostPath /var/log/debug-capture). This copies them to ./pcaps/<pod>/.
set -eu

NS=debug-network
SELECTOR=app=debug-capture
DEST=./pcaps

mkdir -p "$DEST"

PODS=$(kubectl -n "$NS" get pods -l "$SELECTOR" -o jsonpath='{.items[*].metadata.name}')

if [ -z "$PODS" ]; then
  echo "No capture pods found (namespace=$NS selector=$SELECTOR)."
  exit 1
fi

for POD in $PODS; do
  echo "==> Copying captures from $POD"
  mkdir -p "$DEST/$POD"
  # Copy directory contents rather than nesting another captures directory.
  kubectl -n "$NS" cp -c tcpdump "$POD:/captures/." "$DEST/$POD"
done

echo "Done. pcaps saved under $DEST/"
find "$DEST" -name '*.pcap' -print
