#!/usr/bin/env bash
# Functional test for OpenCost (ADR-010, docs/planning/t1-proven-images.md).
# Run by scripts/smoke-test.sh once OpenCost is up, in the same namespace.
#
# OpenCost's job is to put a price on what runs in the cluster. The first
# thing it must get right is the price of each node, which it works out from
# the Kubernetes API and its pricing model, and publishes as a metric that
# everything else is computed from. This proves:
#   - for a node that really exists in this cluster, OpenCost publishes
#     node_total_hourly_cost with a price above zero;
#   - it also publishes that node's CPU and memory prices.
# Control: it publishes nothing for a node that does not exist, so a price for
# the real node is not just "every question gets a number".
#
# ⚠️ Not covered: allocation of cost to namespaces and workloads. That needs a
# Prometheus holding hours of container metrics; the one in this test scrapes
# only itself.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:-smoke}
TIMEOUT=${TEST_TIMEOUT:-90}

metrics() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$POD:9003/proxy/metrics"; }
# price <metric> <node>: the value OpenCost publishes for that node, or nothing
price() {
  metrics | awk -v metric="$1" -v node="node=\"$2\"" '
    index($0, metric "{") == 1 && index($0, node) { print $NF; exit }'
}

node=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
[ -n "$node" ] || {
  echo "FAIL - could not read the name of a node of this cluster" >&2
  exit 1
}
metrics >/dev/null || {
  echo "FAIL - OpenCost does not serve /metrics" >&2
  exit 1
}

ghost=$(price node_total_hourly_cost no-such-node)
if [ -n "$ghost" ]; then
  echo "FAIL - control: OpenCost publishes a price ($ghost) for a node that does not exist" >&2
  exit 1
fi
echo "ok   - control: no price for a node that does not exist"

# The prices appear once OpenCost has read the nodes and run its first pass.
deadline=$(($(date +%s) + TIMEOUT * 2))
total=""
while :; do
  total=$(price node_total_hourly_cost "$node")
  [ -n "$total" ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - OpenCost published no node_total_hourly_cost for node $node within $((TIMEOUT * 2))s" >&2
    echo "  what it publishes about nodes:" >&2
    metrics | grep '^node_' | head -n 8 | sed 's/^/    /' >&2 || true
    exit 1
  fi
  sleep 5
done
positive() { awk -v v="$1" 'BEGIN { exit !(v + 0 > 0) }'; }
positive "$total" || {
  echo "FAIL - the hourly price of node $node is '$total', expected a number above zero." >&2
  echo "       Zero means OpenCost has no pricing: can it write to /var/configs?" >&2
  exit 1
}
echo "ok   - OpenCost priced node $node: $total per hour"

for metric in node_cpu_hourly_cost node_ram_hourly_cost; do
  value=$(price "$metric" "$node")
  positive "${value:-0}" || {
    echo "FAIL - $metric for node $node is '${value:-missing}', expected a number above zero" >&2
    exit 1
  }
done
echo "ok   - and its CPU and memory prices are above zero"
