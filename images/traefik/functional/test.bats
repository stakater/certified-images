#!/usr/bin/env bats
# Functional test for Traefik as a Kubernetes Gateway API controller (ADR-010,
# Jira SA-9901). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has Traefik, the backends (whoami,
# whoami-tls), the test CA and the client pod up.
#
# setup_file applies one Gateway (an HTTPS listener with a certificate from a
# Secret, allowing routes from its own namespace; and an HTTP listener that
# allows routes only from namespaces labelled for it, which this one is not)
# and the routes. The cases prove Traefik:
#   - serves an HTTPRoute over HTTPS with the listener's certificate;
#   - routes a gRPC call by its GRPCRoute, and not a method the route leaves out;
#   - re-encrypts to a TLS backend under BackendTLSPolicy, checks the backend's
#     certificate against the CA and the hostname, and refuses a wrong hostname;
#   - passes a websocket upgrade through;
#   - does not attach a route that the listener's allowedRoutes does not allow;
#   - serves its dashboard, which shows the UI built in this image's build is in
#     the binary.
# Every case has its control. Requests go from the client pod with curl.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  # Applied again on every run, unchanged: the test passes twice in the same
  # namespace (scripts/smoke-test.sh).
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: gw
spec:
  gatewayClassName: traefik-$NS
  listeners:
    - name: https
      protocol: HTTPS
      port: 8443
      tls:
        mode: Terminate
        certificateRefs:
          - name: gateway-tls
      allowedRoutes:
        namespaces:
          from: Same
    - name: http-selected
      protocol: HTTP
      port: 8000
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels:
              stakater.com/traefik-routes: allowed
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: app
spec:
  parentRefs:
    - name: gw
      sectionName: https
  hostnames: [app.example.test]
  rules:
    - backendRefs:
        - name: whoami
          port: 8080
---
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata:
  name: grpc
spec:
  parentRefs:
    - name: gw
      sectionName: https
  hostnames: [grpc.example.test]
  rules:
    - matches:
        - method:
            type: Exact
            service: whoami.Whoami
            method: Whoami
      backendRefs:
        - name: whoami
          port: 8080
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: secure
spec:
  parentRefs:
    - name: gw
      sectionName: https
  hostnames: [secure.example.test]
  rules:
    - backendRefs:
        - name: whoami-tls
          port: 443
---
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: secure
spec:
  targetRefs:
    - group: ""
      kind: Service
      name: whoami-tls
  validation:
    caCertificateRefs:
      - group: ""
        kind: ConfigMap
        name: test-ca
    hostname: backend.example.test
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: wrong
spec:
  parentRefs:
    - name: gw
      sectionName: https
  hostnames: [wrong.example.test]
  rules:
    - backendRefs:
        - name: whoami-tls-wrong
          port: 443
---
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: wrong
spec:
  targetRefs:
    - group: ""
      kind: Service
      name: whoami-tls-wrong
  validation:
    caCertificateRefs:
      - group: ""
        kind: ConfigMap
        name: test-ca
    hostname: wrong.example.test
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: blocked
spec:
  parentRefs:
    - name: gw
      sectionName: http-selected
  hostnames: [blocked.example.test]
  rules:
    - backendRefs:
        - name: whoami
          port: 8080
YAML
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# get <url> [curl arguments]: the body, then the HTTP status on the last line
# (000 when there was no answer). From the client pod, trusting the test CA.
get() {
  local url=$1
  shift
  kubectl -n "$NS" exec client -- curl -sS --max-time 10 --cacert /ca/ca.crt -w '\n%{http_code}' "$@" "$url" 2>/dev/null || true
}
# https_get <host> <path>: through the Gateway's HTTPS listener, as <host>.
https_get() { get "https://$1$2" --connect-to "$1:443:traefik:8443"; }
status_of() { printf '%s\n' "$1" | tail -n1; }

# grpc_call <method path>: a gRPC call with an empty request, through the
# HTTPS listener as grpc.example.test; the response body in hex.
grpc_call() {
  kubectl -n "$NS" exec client -- sh -c "printf '\\000\\000\\000\\000\\000' |
    curl -sS --max-time 10 --http2 --cacert /ca/ca.crt --connect-to grpc.example.test:443:traefik:8443 \
      -H 'content-type: application/grpc' -H 'te: trailers' --data-binary @- https://grpc.example.test$1 |
    od -An -tx1 | tr -d ' \\n'" 2>/dev/null || true
}
# The WhoamiReply whoami sends: field 1 (name), 12 bytes, "whoami-plain".
WHOAMI_REPLY=0a0c77686f616d692d706c61696e
# The BenchReply it would send for Bench: a 2-byte message, data = 1.
BENCH_REPLY=00000000020801

# websocket <path>: the response headers to a websocket handshake (RFC 6455's
# example key) sent to app.example.test<path> over HTTPS.
websocket() {
  kubectl -n "$NS" exec client -- sh -c "curl -sS -i -N --http1.1 --max-time 5 --cacert /ca/ca.crt \
    --connect-to app.example.test:443:traefik:8443 -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
    -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' https://app.example.test$1; true" 2>/dev/null |
    tr -d '\r' || true
}

app_served() {
  local out
  out=$(https_get app.example.test /)
  [ "$(status_of "$out")" = 200 ] && printf '%s' "$out" | grep -q '^Name: whoami-plain'
}
grpc_routed() { case "$(grpc_call /whoami.Whoami/Whoami)" in *"$WHOAMI_REPLY"*) return 0 ;; *) return 1 ;; esac; }
secure_served() {
  local out
  out=$(https_get secure.example.test /)
  [ "$(status_of "$out")" = 200 ] && printf '%s' "$out" | grep -q '^Name: whoami-tls'
}
wrong_refused() {
  local out code
  out=$(https_get wrong.example.test /)
  code=$(status_of "$out")
  # An answer from Traefik (5xx) that is not the backend's.
  [ "${code:0:1}" = 5 ] && ! printf '%s' "$out" | grep -q '^Name: whoami-tls'
}
upgraded() {
  local out
  out=$(websocket /echo)
  printf '%s' "$out" | grep -q '^HTTP/1.1 101' &&
    printf '%s' "$out" | grep -qi '^Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=$'
}
blocked_status() {
  kubectl -n "$NS" get httproute blocked -o json |
    jq -r '[.status.parents[]?.conditions[]? | select(.type == "Accepted") | "\(.status)/\(.reason)"] | join(",")'
}
blocked_not_attached() { [ "$(blocked_status)" = "False/NotAllowedByListeners" ]; }

@test "control: a host that no route names gets 404 from Traefik over HTTPS" {
  eventually "$TIMEOUT" app_served || fail "Traefik did not serve app.example.test within ${TIMEOUT}s, so the control means nothing"
  run https_get nothing.example.test /
  [ "$(status_of "$output")" = 404 ] || fail "a host no route names got $(status_of "$output"), not 404"
}

@test "HTTPRoute over HTTPS: served with the listener's certificate from its Secret, verified against the test CA" {
  eventually "$TIMEOUT" app_served || fail "https://app.example.test/ did not answer 200 from whoami within ${TIMEOUT}s"
  run kubectl -n "$NS" exec client -- curl -sS --max-time 10 --cacert /ca/ca.crt --connect-to app.example.test:443:traefik:8443 \
    -o /dev/null -w '%{ssl_verify_result}' https://app.example.test/
  assert_success
  assert_output "0"
}

@test "GRPCRoute: a call to the method it names reaches the gRPC backend" {
  eventually "$TIMEOUT" grpc_routed || fail "/whoami.Whoami/Whoami did not return whoami's reply within ${TIMEOUT}s"
}

@test "control: a method the GRPCRoute does not name is not forwarded" {
  eventually "$TIMEOUT" grpc_routed || fail "the GRPCRoute does not work at all, so the control means nothing"
  run grpc_call /whoami.Whoami/Bench
  refute_output --partial "$BENCH_REPLY"
}

@test "BackendTLSPolicy: re-encrypts to the TLS backend, whose certificate is checked against the CA and the hostname" {
  eventually "$TIMEOUT" secure_served || fail "https://secure.example.test/ did not reach whoami-tls within ${TIMEOUT}s"
}

@test "control: BackendTLSPolicy with a hostname the backend's certificate does not have is refused" {
  eventually "$TIMEOUT" secure_served || fail "BackendTLSPolicy does not work at all, so the control means nothing"
  eventually "$TIMEOUT" wrong_refused || fail "with hostname wrong.example.test the request was not refused: $(https_get wrong.example.test / | tail -n3)"
}

@test "a websocket upgrade passes through to the backend (101, with the backend's accept key)" {
  eventually "$TIMEOUT" upgraded || fail "no websocket upgrade on /echo within ${TIMEOUT}s: $(websocket /echo | head -n5)"
}

@test "control: a request with upgrade headers to a path that is not a websocket is not upgraded" {
  eventually "$TIMEOUT" upgraded || fail "the websocket upgrade does not work at all, so the control means nothing"
  run websocket /
  refute_line --regexp '^HTTP/1.1 101'
  assert_line --regexp '^HTTP/[0-9.]+ 200'
}

@test "allowedRoutes: a route from a namespace the listener does not select is not attached, and not served" {
  eventually "$TIMEOUT" blocked_not_attached || fail "HTTPRoute blocked is not reported as NotAllowedByListeners (status: $(blocked_status))"
  run get http://blocked.example.test/ --connect-to blocked.example.test:80:traefik:8000
  [ "$(status_of "$output")" = 404 ] || fail "blocked.example.test answered $(status_of "$output"), not 404"
  refute_output --partial "Name: whoami-plain"
}

@test "the dashboard is served from the binary: its page and a script it loads" {
  eventually "$TIMEOUT" sh -c "kubectl -n '$NS' exec client -- curl -sf --max-time 5 http://traefik:8080/ping >/dev/null 2>&1" ||
    fail "Traefik's /ping did not answer within ${TIMEOUT}s"
  run get http://traefik:8080/dashboard/
  [ "$(status_of "$output")" = 200 ] || fail "/dashboard/ answered $(status_of "$output")"
  asset=$(printf '%s' "$output" | grep -o 'assets/[A-Za-z0-9_.-]*\.js' | head -n1)
  [ -n "$asset" ] || fail "the dashboard page loads no script from assets/: the UI was not built in"
  run get "http://traefik:8080/dashboard/$asset"
  [ "$(status_of "$output")" = 200 ] || fail "/dashboard/$asset answered $(status_of "$output")"
  refute_line --index 0 --regexp '^[[:space:]]*<'
}

@test "the API reports the pinned version" {
  run get http://traefik:8080/api/version
  [ "$(status_of "$output")" = 200 ] || fail "/api/version answered $(status_of "$output")"
  assert_output --partial "\"Version\":\"${TEST_PACKAGE_VERSION:-v3.8.0}\""
}
