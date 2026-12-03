#!/usr/bin/env bats
# Functional test for the NetBird management server (ADR-010,
# docs/planning/f1-functional-tests.md), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has it up as pod "management".
#
# Proves the server does the first thing a control plane must do, and that the
# part of it built with cgo (the embedded SQLite) works on UBI:
#   - a new instance says it needs setting up;
#   - the API refuses a request without a login;
#   - creating the first user succeeds, and the instance then says it no
#     longer needs setting up: the user was written to the database and read
#     back;
#   - the embedded identity provider serves its discovery document under the
#     configured issuer;
#   - persistence (ADR-010 layer 3; copied from Hummingbird's "persistence"
#     tests): what it stored survives a restart, and survives being killed.
#     The data directory is a volume that outlives the pod (smoke/deploy.sh).
# Not covered: peers. That needs a client, a signal and a relay server
# together (a stack test, not built yet).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PROXY="/api/v1/namespaces/$NS/pods/management:8080/proxy"
  export ISSUER=http://127.0.0.1:8080/oauth2 # as in smoke/deploy.sh
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

setup_required() {
  local i
  i=$(kubectl get --raw "$PROXY/api/instance") || return 1
  jq -r '.setup_required' <<<"$i"
}
create_owner() {
  printf '%s' '{"email":"owner@smoke.invalid","password":"Smoke-test-only-1!","name":"Smoke Owner"}' |
    kubectl create --raw "$PROXY/api/setup" -f -
}
issuer() {
  local d
  d=$(kubectl get --raw "$PROXY/oauth2/.well-known/openid-configuration") || return 1
  jq -r '.issuer // ""' <<<"$d"
}
restart() { # restart [extra arguments for kubectl delete]
  restart_pod "$NS" management "$((TIMEOUT * 2))" "${1:-}" || {
    kubectl -n "$NS" logs management --tail=15 >&2 || true
    return 1
  }
}

@test "a new instance says it needs setting up" {
  run setup_required
  assert_success
  assert_output true
}

# Control: without a login the API must refuse, so the success below is not
# just "every request succeeds".
@test "control: /api/users refuses a request without a login" {
  run kubectl get --raw "$PROXY/api/users"
  assert_failure
}

@test "the first user is created and stored: the instance no longer needs setting up" {
  run create_owner
  assert_success
  user=$(jq -r '.user_id // ""' <<<"$output")
  [ -n "$user" ] || fail "creating the first user returned no user_id: $output"
  run setup_required
  assert_success
  assert_output false
}

@test "the embedded identity provider serves discovery for its configured issuer" {
  run issuer
  assert_success
  assert_output "$ISSUER"
}

@test "the first user is still there after a clean restart" {
  restart || fail "the management server did not come back after being stopped"
  run setup_required
  assert_success
  assert_output false
}

@test "and after being killed" {
  restart "--grace-period=0 --force" || fail "the management server did not come back after being killed"
  run setup_required
  assert_success
  assert_output false
}
