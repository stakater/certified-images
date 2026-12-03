#!/usr/bin/env bats
# Functional test for Dex (ADR-010), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once Dex is up as pod "smoke", in the same namespace.
#
# Proves Dex does what an OpenID Connect provider must do first:
#   - it serves a discovery document whose issuer is the configured one;
#   - it serves at least one signing key at the address that document names;
#   - it does NOT serve a discovery document under a different issuer path;
#   - it logs a known user in and issues a signed ID token, and refuses a
#     wrong password.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ISSUER=http://127.0.0.1:5556/dex # as in image.yaml's smoke config
}

teardown_file() {
  kubectl -n "$NS" delete pod dex-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

get() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$POD:5556/proxy$1"; }
has_key() { [ "$(get /dex/keys 2>/dev/null | jq -r '(.keys // []) | length' 2>/dev/null || echo 0)" -ge 1 ]; }
login() { # <password>: the token endpoint's answer to a password login
  local ip
  ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
  kubectl -n "$NS" exec dex-client -- curl -s -m 10 -u functional-client:functional-client-secret \
    -d grant_type=password -d scope=openid -d username=user@smoke.invalid --data-urlencode "password=$1" \
    "http://$ip:5556/dex/token"
}

@test "serves OpenID Connect discovery for its configured issuer, with authorization, token and key endpoints" {
  discovery=$(get /dex/.well-known/openid-configuration) ||
    fail "no OpenID Connect discovery document at /dex/.well-known/openid-configuration"
  run jq -r '.issuer // ""' <<<"$discovery"
  assert_output "$ISSUER"
  for field in authorization_endpoint token_endpoint jwks_uri; do
    run jq -r --arg f "$field" '.[$f] // ""' <<<"$discovery"
    assert_success
    [ -n "$output" ] || fail "discovery document has no $field"
  done
}

@test "serves at least one signing key" {
  # Signing keys are generated at start-up; allow them a moment.
  eventually "$TIMEOUT" has_key || fail "no signing key at /dex/keys within ${TIMEOUT}s"
}

@test "no discovery document outside the issuer path" {
  run get /other/.well-known/openid-configuration
  assert_failure
}

# It does what an identity provider is for: log a user in and issue a signed
# token (ADR-010 layer 3: more than one scenario). The user and the client are
# in the smoke configuration (image.yaml). A form post cannot be made through
# kubectl's proxy, so it is made from a small client pod.
@test "control: a wrong password gets no token" {
  client_pod "$NS" dex-client "${TEST_RUN_AS_USER:-}" ||
    fail "could not start the client pod the login is made from"
  refused=$(login wrong-password) || true
  if jq -e '.id_token' <<<"$refused" >/dev/null 2>&1; then
    fail "control: Dex issued a token for a wrong password"
  fi
}

@test "it logs the user in and issues a signed ID token from the configured issuer" {
  answer=$(login password) || true
  token=$(jq -r '.id_token // ""' <<<"$answer" 2>/dev/null || true)
  [[ "$token" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] ||
    fail "Dex did not issue an ID token for the right password. It answered: $(printf '%s' "$answer" | cut -c1-200)"
  # The token's middle part says who issued it and for whom.
  claims=$(printf '%s' "$token" | cut -d. -f2 | tr '_-' '/+')
  case $((${#claims} % 4)) in 2) claims="$claims==" ;; 3) claims="$claims=" ;; esac
  claims=$(printf '%s' "$claims" | base64 -d 2>/dev/null || printf '%s' "$claims" | base64 -D 2>/dev/null || true)
  run jq -r '.iss // ""' <<<"$claims"
  assert_output "$ISSUER"
}
