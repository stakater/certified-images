#!/usr/bin/env bats
# Functional test for the NetBird management server (ADR-010,
# docs/planning/f1-functional-tests.md), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has it up as pod "management".
#
# Each run brings up an instance of its own: a copy of that pod (same
# configuration, restrictions and no-internet init container), from TEST_IMAGE,
# with a new, empty data volume and a name unique to the run. So "a new
# instance" is new on every run: a second run, and the mutation check
# (PR #164), do not meet the user the first run created.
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
#     The data directory is a volume that outlives the pod (made below).
# Not covered: peers. That needs a client, a signal and a relay server
# together (a stack test, not built yet).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  POD=management-$(date +%s)$RANDOM
  export POD
  export PROXY="/api/v1/namespaces/$NS/pods/$POD:8080/proxy"
  export ISSUER=http://127.0.0.1:8080/oauth2 # as in smoke/deploy.sh
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $POD
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
YAML
  kubectl -n "$NS" get pod management -o json | jq --arg name "$POD" --arg image "${TEST_IMAGE:?TEST_IMAGE must be set}" '{
    apiVersion, kind,
    metadata: { name: $name, labels: .metadata.labels },
    spec: (.spec | del(.nodeName, .serviceAccount, .serviceAccountName, .tolerations, .priority, .preemptionPolicy,
      .schedulerName, .dnsPolicy, .enableServiceLinks, .terminationGracePeriodSeconds)
      | .containers |= map(.image = $image)
      | .volumes |= map(if .name == "data" then .persistentVolumeClaim.claimName = $name else . end)) }' |
    kubectl -n "$NS" apply -f - >/dev/null || {
    echo "could not start an instance of the management server for this run" >&2
    return 1
  }
  kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
    kubectl -n "$NS" logs "$POD" --tail=15 >&2 || true
    echo "this run's instance of the management server did not become Ready" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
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
  restart_pod "$NS" "$POD" "$((TIMEOUT * 2))" "${1:-}" || {
    kubectl -n "$NS" logs "$POD" --tail=15 >&2 || true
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
