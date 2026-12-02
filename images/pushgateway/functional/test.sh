#!/usr/bin/env bash
# Functional test for the Prometheus Pushgateway (ADR-010).
# Run by scripts/smoke-test.sh once the image is up as pod "smoke".
#
# Proves it does its three jobs, from a client pod in the same namespace
# (pushing is a POST with a text body, which kubectl's proxy cannot make):
#   - a group of metrics pushed by a job is stored and exposed on /metrics,
#     with the job and instance labels the push named;
#   - a push that is not valid exposition format is refused, and nothing of
#     it is stored;
#   - a deleted group is gone.
# Control: the metric is not exposed before it is pushed. Where pushgateway is
# not running the push gets no answer, and the test fails saying so.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:-smoke}
VALUE=$((RANDOM + 1000))

# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"
client_pod "$NS" pushgateway-client "${TEST_RUN_AS_USER:-}" || {
  echo "FAIL - could not start the client pod the pushes are made from" >&2
  exit 1
}
trap 'kubectl -n "$NS" delete pod pushgateway-client --wait=false >/dev/null 2>&1 || true' EXIT
ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
base="http://$ip:9091"
curl_() { kubectl -n "$NS" exec pushgateway-client -- curl -s -m 10 "$@"; }
exposed() { { curl_ "$base/metrics" || true; } | grep -E '^functional_test_value\{' || true; }

if [ -n "$(exposed)" ]; then
  echo "FAIL - control: functional_test_value is exposed before anything was pushed" >&2
  exit 1
fi
echo "ok   - control: nothing is exposed before the push"

code=$(curl_ -o /dev/null -w '%{http_code}' --data-binary "functional_test_value $VALUE
" "$base/metrics/job/functional/instance/smoke") || code="no answer"
if [ "$code" != "200" ]; then
  echo "FAIL - a valid push was answered with: HTTP $code, expected 200 (is pushgateway running in pod $POD?)" >&2
  exit 1
fi
line=$(exposed)
case "$line" in
  *'instance="smoke"'*'job="functional"'*" $VALUE" | *'job="functional"'*'instance="smoke"'*" $VALUE") ;;
  *)
    echo "FAIL - after the push, /metrics shows '${line:-nothing}', expected functional_test_value with job=functional, instance=smoke and value $VALUE" >&2
    exit 1
    ;;
esac
echo "ok   - a pushed group is stored and exposed with its job and instance labels ($line)"

code=$(curl_ -o /dev/null -w '%{http_code}' --data-binary 'this is { not metrics
' "$base/metrics/job/broken") || code="no answer"
case "$code" in
  4??) ;;
  *)
    echo "FAIL - an invalid push was answered with HTTP $code, expected a 4xx refusal" >&2
    exit 1
    ;;
esac
if curl_ "$base/metrics" | grep -q 'job="broken"'; then
  echo "FAIL - something of the invalid push was stored" >&2
  exit 1
fi
echo "ok   - an invalid push is refused (HTTP $code) and nothing of it is stored"

code=$(curl_ -o /dev/null -w '%{http_code}' -X DELETE "$base/metrics/job/functional/instance/smoke") || code="no answer"
if [ "$code" != "202" ] && [ "$code" != "200" ]; then
  echo "FAIL - deleting the group was answered with HTTP $code" >&2
  exit 1
fi
if [ -n "$(exposed)" ]; then
  echo "FAIL - the group is still exposed after it was deleted" >&2
  exit 1
fi
echo "ok   - a deleted group is no longer exposed"
