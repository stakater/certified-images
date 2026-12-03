#!/usr/bin/env bats
# Functional test for kube-state-metrics (ADR-010,
# docs/planning/f1-functional-tests.md), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the pod is up, in the same namespace.
#
# Proves it does its job: an object created in the cluster shows up in the
# metrics it serves.
# Control: the metric for that object is not there before the object exists,
# so a pass cannot come from something left behind.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export NAME=ksm-functional
  export SERIES="kube_configmap_info{namespace=\"$NS\",configmap=\"$NAME\"}"
}

teardown_file() {
  kubectl -n "$NS" delete configmap "$NAME" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

metrics() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$POD:8080/proxy/metrics"; }
# The output is captured and handed to grep as a here-string, not through a
# pipe: with pipefail, grep -q closing a pipe early makes a match look like a
# failure.
reports() { # reports <fixed string>: is it in the metrics served now?
  local out
  out=$(metrics) || return 1
  grep -qF -- "$1" <<<"$out"
}
has_series() { reports "$SERIES"; }
namespace_reported() { reports "kube_configmap_info{namespace=\"$NS\","; }

@test "control: ConfigMaps of the namespace are reported, and ksm-functional is not among them" {
  run metrics
  assert_success
  # The ConfigMap metrics must already be flowing, or "absent" proves nothing.
  eventually "$TIMEOUT" namespace_reported || {
    echo "--- ConfigMap series served (first 3), and the pod's last lines:" >&2
    metrics | grep '^kube_configmap' | sed -n '1,3p' >&2 || true
    kubectl -n "$NS" logs "$POD" --tail=5 >&2 || true
    fail "no ConfigMap of this namespace is reported within ${TIMEOUT}s (kube-root-ca.crt should be)"
  }
  run has_series
  assert_failure
}

@test "a ConfigMap created just now is reported in the metrics" {
  kubectl -n "$NS" create configmap "$NAME" --from-literal=k=v >/dev/null
  eventually "$TIMEOUT" has_series || fail "the new ConfigMap was not reported within ${TIMEOUT}s"
}
