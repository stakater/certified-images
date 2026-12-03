#!/usr/bin/env bats
# Upgrade test for etcd-wrapper (story T.2 step 2, ADR-010): the previous
# published release (TEST_PREVIOUS_IMAGE) runs etcd on a persistent volume and
# stores a key; the pod is then started again from this build (TEST_IMAGE) on
# the same volume, and must read the key back and take a new write.
# Run by scripts/smoke-test.sh after the functional test, with the pod shape of
# smoke/deploy.sh under its own name. Re-runnable: every name carries this
# run's number.
# Control: the key does not exist before the previous release writes it.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PREVIOUS=${TEST_PREVIOUS_IMAGE:?TEST_PREVIOUS_IMAGE must be set}
  export NEW=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN="$(date +%s)$RANDOM"
  export NAME="etcd-up-$RUN"
  export CLAIM="$NAME-data"
  export PROXY="/api/v1/namespaces/$NS/pods/$NAME-0"
  export KEY="upgrade-key-$RUN"
  export VALUE="written-by-the-previous-release-$RUN"
  export DEPLOY="$BATS_TEST_DIRNAME/../smoke/deploy.sh"
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $CLAIM
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
YAML
}

teardown_file() {
  kubectl -n "$NS" delete pod "$NAME-0" --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$CLAIM" service "$NAME-peer" configmap "$NAME-config" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# deploy <image>: the etcd pod of smoke/deploy.sh, on the claim. Its own "ok"
# lines are kept out of bats's output, and shown if it fails.
deploy() {
  if ! ETCD_SMOKE_NAME="$NAME" ETCD_DATA_CLAIM="$CLAIM" TEST_IMAGE="$1" "$DEPLOY" >"$BATS_FILE_TMPDIR/deploy.log" 2>&1; then
    sed 's/^/# /' "$BATS_FILE_TMPDIR/deploy.log"
    return 1
  fi
}
etcd_image() { kubectl -n "$NS" get pod "$NAME-0" -o jsonpath='{.spec.containers[?(@.name=="etcd")].image}'; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
etcd() { # etcd <put|range> <json body>: etcd's HTTP API, through the API server
  printf '%s' "$2" >"$BATS_TEST_TMPDIR/body.json"
  kubectl create --raw "$PROXY:2379/proxy/v3/kv/$1" -f "$BATS_TEST_TMPDIR/body.json"
}
put() { etcd put "{\"key\":\"$(b64 "$1")\",\"value\":\"$(b64 "$2")\"}"; }
count() {
  local r
  r=$(etcd range "{\"key\":\"$(b64 "$1")\"}") || return 1
  jq -r '.count // "0"' <<<"$r"
}
read_back() {
  local r
  r=$(etcd range "{\"key\":\"$(b64 "$1")\"}") || return 1
  jq -r '.kvs[0].value // ""' <<<"$r" | base64 -d
}

@test "the previous release runs etcd with its data on a persistent volume" {
  run deploy "$PREVIOUS"
  assert_success
  run etcd_image
  assert_output "$PREVIOUS"
}

@test "control: the key does not exist before the previous release writes it" {
  run count "$KEY"
  assert_success
  assert_output 0
}

@test "the previous release stores a key" {
  run put "$KEY" "$VALUE"
  assert_success
  run read_back "$KEY"
  assert_output "$VALUE"
}

@test "started again from this build on the same volume, etcd is up" {
  run kubectl -n "$NS" delete pod "$NAME-0" --wait=true --timeout=120s
  assert_success
  run deploy "$NEW"
  assert_success
  run etcd_image
  assert_output "$NEW"
}

@test "this build reads back the key the previous release wrote" {
  run read_back "$KEY"
  assert_success
  assert_output "$VALUE"
}

@test "this build takes a new write" {
  run put "$KEY-after" "written-by-this-build"
  assert_success
  run read_back "$KEY-after"
  assert_output "written-by-this-build"
}
