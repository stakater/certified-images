#!/usr/bin/env bats
# Functional test for kube-rbac-proxy (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the proxy up in front of a pushgateway, in the same
# pod, behind the Service "kube-rbac-proxy" on 8443.
#
# Proves it does its job, guarding a metrics endpoint with Kubernetes RBAC:
#   - a token whose service account RBAC lets GET /metrics gets the upstream's
#     metrics through the proxy (TokenReview, then SubjectAccessReview allowed);
#   - the same token on a path RBAC does not grant is refused with 403, so the
#     decision is per path and not "any valid token";
#   - a valid token without the permission is refused with 403;
#   - no token, or a token Kubernetes does not know, is refused with 401.
# Control: the upstream serves its metrics inside the pod, and cannot be
# reached from outside it except through the proxy, so a 200 can only have
# come through the proxy.
#
# Requests come from a client pod (UBI minimal, curl) with a per-run name.
# Tokens are made fresh per run with "kubectl create token" for the service
# accounts in smoke/rbac.yaml, and go to curl on stdin, never in an argument.
# bats runs the cases in this order.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export URL=https://kube-rbac-proxy:8443
  CLIENT=krp-client-$(date +%s)$RANDOM
  export CLIENT
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}" || {
    echo "the client pod did not start" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete pod "$CLIENT" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# get <path> [token]: from the client pod, through the proxy. Prints the body,
# then the HTTP status on the last line (000 if nothing answered).
get() {
  local header=""
  [ -z "${2:-}" ] || header="Authorization: Bearer $2"
  printf '%s\n' "$header" | kubectl -n "$NS" exec -i "$CLIENT" -- \
    curl -sk -m 10 -H @- -w '\n%{http_code}' "$URL$1" || true
}
status() { tail -n 1 <<<"$1"; }
token() { kubectl -n "$NS" create token "$1"; }
# The output is handed to grep as a here-string, not through a pipe: with
# pipefail, grep -q closing a pipe early makes a match look like a failure.
served_through_proxy() {
  local out
  out=$(get /metrics "$(token metrics-reader)")
  [ "$(status "$out")" = 200 ] && grep -q '^pushgateway_build_info' <<<"$out"
}

@test "control: the upstream serves metrics in its pod, and outside the pod only the proxy reaches it" {
  run kubectl -n "$NS" exec deployment/kube-rbac-proxy -c upstream -- curl -s -m 5 http://127.0.0.1:9091/metrics
  assert_success
  assert_output --partial pushgateway_build_info
  ip=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=kube-rbac-proxy -o jsonpath='{.items[0].status.podIP}')
  [ -n "$ip" ] || fail "the proxy's pod has no IP"
  run kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$ip:9091/metrics"
  [ "$status" -ne 0 ] || fail "the upstream answered from outside its pod ($output), so a 200 would not prove the proxy let it through"
}

@test "no token, or one Kubernetes does not know, is refused with 401" {
  out=$(get /metrics)
  [ "$(status "$out")" = 401 ] || fail "without a token: HTTP $(status "$out"), not 401"
  out=$(get /metrics not-a-real-token)
  [ "$(status "$out")" = 401 ] || fail "with an unknown token: HTTP $(status "$out"), not 401"
}

@test "a valid token without RBAC permission for /metrics is refused with 403" {
  out=$(get /metrics "$(token no-access)")
  [ "$(status "$out")" = 403 ] || fail "HTTP $(status "$out"), not 403"
  run grep -c '^pushgateway_build_info' <<<"$out"
  assert_output 0
}

@test "a token RBAC allows to GET /metrics gets the upstream's metrics through the proxy" {
  eventually "$TIMEOUT" served_through_proxy || {
    out=$(get /metrics "$(token metrics-reader)")
    kubectl -n "$NS" logs deployment/kube-rbac-proxy -c kube-rbac-proxy --tail=5 >&2 || true
    fail "no metrics through the proxy within ${TIMEOUT}s (last status: HTTP $(status "$out"))"
  }
}

@test "the same token is refused with 403 on a path RBAC does not grant it" {
  out=$(get /-/ready "$(token metrics-reader)")
  [ "$(status "$out")" = 403 ] || fail "GET /-/ready: HTTP $(status "$out"), not 403"
}
