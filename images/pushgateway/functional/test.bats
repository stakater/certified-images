#!/usr/bin/env bats
# Functional test for the Prometheus Pushgateway (ADR-010), in bats: the
# harness spike of story T.2 (SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the image is up as pod "smoke".
#
# Proves it does its three jobs, from a client pod in the same namespace
# (pushing is a POST with a text body, which kubectl's proxy cannot make).
# Control: the metric is not exposed before it is pushed.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export VALUE=$((RANDOM + 1000))
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" pushgateway-client "${TEST_RUN_AS_USER:-}"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):9091"
  export BASE
}

teardown_file() {
  kubectl -n "$NS" delete pod pushgateway-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

curl_() { kubectl -n "$NS" exec pushgateway-client -- curl -s -m 10 "$@"; }
http() { curl_ -o /dev/null -w '%{http_code}' "$@" || echo "no answer"; }
exposed() { { curl_ "$BASE/metrics" || true; } | grep -E '^functional_test_value\{' || true; }

@test "control: nothing is exposed before the push" {
  run exposed
  assert_output ""
}

@test "a pushed group is stored and exposed with its job and instance labels" {
  run http --data-binary "functional_test_value $VALUE
" "$BASE/metrics/job/functional/instance/smoke"
  assert_output 200
  run exposed
  assert_output --partial 'job="functional"'
  assert_output --partial 'instance="smoke"'
  assert_output --regexp " $VALUE\$"
}

@test "an invalid push is refused (4xx) and nothing of it is stored" {
  run http --data-binary 'this is { not metrics
' "$BASE/metrics/job/broken"
  assert_output --regexp '^4[0-9][0-9]$'
  run curl_ "$BASE/metrics"
  refute_output --partial 'job="broken"'
}

@test "a deleted group is no longer exposed" {
  run http -X DELETE "$BASE/metrics/job/functional/instance/smoke"
  assert_output --regexp '^20[02]$'
  run exposed
  assert_output ""
}
