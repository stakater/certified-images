#!/usr/bin/env bats
# Functional test for OpenCost (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once OpenCost is up, in the same namespace.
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
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
  [ -n "$NODE" ] || {
    echo "could not read the name of a node of this cluster" >&2
    return 1
  }
  export NODE
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

metrics() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$POD:9003/proxy/metrics"; }
# price <metric> <node>: the value OpenCost publishes for that node, or nothing
price() {
  metrics | awk -v metric="$1" -v node="node=\"$2\"" '
    index($0, metric "{") == 1 && index($0, node) { print $NF; exit }'
}
priced() { [ -n "$(price node_total_hourly_cost "$NODE")" ]; }
positive() { awk -v v="$1" 'BEGIN { exit !(v + 0 > 0) }'; }

@test "control: no price for a node that does not exist" {
  run metrics
  assert_success
  run price node_total_hourly_cost no-such-node
  assert_output ""
}

@test "OpenCost priced a node of this cluster above zero per hour" {
  # The prices appear once OpenCost has read the nodes and run its first pass.
  eventually $((TIMEOUT * 2)) priced || {
    echo "  what it publishes about nodes:" >&2
    metrics | grep '^node_' | head -n 8 | sed 's/^/    /' >&2 || true
    fail "OpenCost published no node_total_hourly_cost for node $NODE within $((TIMEOUT * 2))s"
  }
  total=$(price node_total_hourly_cost "$NODE")
  positive "$total" ||
    fail "the hourly price of node $NODE is '$total', expected a number above zero. Zero means OpenCost has no pricing: can it write to /var/configs?"
}

@test "and its CPU and memory prices are above zero" {
  for metric in node_cpu_hourly_cost node_ram_hourly_cost; do
    value=$(price "$metric" "$NODE")
    positive "${value:-0}" ||
      fail "$metric for node $NODE is '${value:-missing}', expected a number above zero"
  done
}
