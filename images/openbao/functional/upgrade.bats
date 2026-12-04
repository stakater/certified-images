#!/usr/bin/env bats
# Upgrade test for OpenBao (story T.2 step 2, ADR-010): the previous published
# release (TEST_PREVIOUS_IMAGE) runs OpenBao as a real server, not in
# development mode: integrated (raft) storage on a persistent volume, so it is
# initialised and unsealed like a production server. It stores a KV secret
# (kv-v2 at secret/). The pod is then started again from this build
# (TEST_IMAGE) on the same volume; it must come up sealed, unseal with the
# previous release's unseal key, read the secret back with the previous
# release's root token, and take a new write.
# OpenBao 2.x has no "file" storage (refused: "unknown storage type file",
# seen 2026-12-03), so raft it is.
# Run by scripts/smoke-test.sh after the functional test. Re-runnable: every
# name carries this run's number. The unseal key and root token exist only in
# this run's temporary directory and this throwaway volume.
# Control: the secret does not exist before the previous release writes it.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PREVIOUS=${TEST_PREVIOUS_IMAGE:?TEST_PREVIOUS_IMAGE must be set}
  export NEW=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN="$(date +%s)$RANDOM"
  export NAME="bao-up-$RUN"
  export CLAIM="$NAME-data"
  export SECRET="secret/upgrade-$RUN"
  export VALUE="written-by-the-previous-release-$RUN"
  export INIT="$BATS_FILE_TMPDIR/init.json"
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
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: $NAME-config
data:
  config.hcl: |
    storage "raft" {
      path    = "/bao/data"
      node_id = "$NAME"
    }
    listener "tcp" {
      address     = "0.0.0.0:8200"
      tls_disable = true
    }
    api_addr     = "http://127.0.0.1:8200"
    cluster_addr = "http://127.0.0.1:8201"
YAML
}

teardown_file() {
  kubectl -n "$NS" delete pod "$NAME" --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$CLAIM" configmap "$NAME-config" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# deploy <image> <seconds>: the server pod on the claim, under restricted pod
# security and with no route to the internet, as the smoke test runs it. Ready
# once it serves, sealed or not.
deploy() {
  local init=${TEST_NO_INTERNET_INIT:-}
  jq -n --arg name "$NAME" --arg image "$1" --arg claim "$CLAIM" --arg uid "${TEST_RUN_AS_USER:-}" \
    --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      initContainers: $init,
      containers: [ {
        name: "app", image: $image, args: [ "server", "-config=/etc/openbao/config.hcl" ],
        ports: [ { containerPort: 8200 } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/v1/sys/health?uninitcode=200&sealedcode=200", port: 8200 }, periodSeconds: 2 },
        volumeMounts: [ { name: "data", mountPath: "/bao/data" }, { name: "config", mountPath: "/etc/openbao", readOnly: true } ]
      } ],
      volumes: [ { name: "data", persistentVolumeClaim: { claimName: $claim } },
                 { name: "config", configMap: { name: ($name + "-config") } } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready "pod/$NAME" --timeout="$2s" >/dev/null
}
image() { kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.spec.containers[0].image}'; }
bao() { # bao <arguments...>: the image's own bao against the server in the pod, with the root token
  local token=""
  [ ! -s "$INIT" ] || token=$(jq -r '.root_token' "$INIT")
  kubectl -n "$NS" exec "$NAME" -c app -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$token" /usr/bin/bao "$@"
}
unseal() { bao operator unseal "$(jq -r '.unseal_keys_b64[0]' "$INIT")" >/dev/null; }
sealed() { bao status -format=json | jq -r '.sealed'; } # bao status exits 2 when sealed
read_back() { bao kv get -field=answer "$1" 2>/dev/null; }
has() { [ "$(read_back "$1")" = "$2" ]; }

@test "the previous release runs OpenBao with raft storage on a persistent volume" {
  # The release that is already published gets longer to start than the build
  # under test: when the build is the stand-in, it must be the build that fails.
  run deploy "$PREVIOUS" "$((TIMEOUT > 120 ? TIMEOUT : 120))"
  assert_success
  run image
  assert_output "$PREVIOUS"
}

@test "the previous release initialises and unseals it, and mounts a KV store" {
  bao operator init -key-shares=1 -key-threshold=1 -format=json >"$INIT" 2>/dev/null ||
    fail "the previous release could not be initialised"
  run unseal
  assert_success
  run --separate-stderr sealed
  assert_output false
  eventually 30 bao secrets enable -path=secret kv-v2 >/dev/null 2>&1 ||
    fail "the previous release could not mount a KV store at secret/"
}

@test "control: the secret does not exist before the previous release writes it" {
  run read_back "$SECRET"
  assert_failure
}

@test "the previous release stores a secret" {
  # A new kv-v2 mount takes a moment before it takes writes.
  eventually 30 bao kv put "$SECRET" answer="$VALUE" >/dev/null 2>&1 ||
    fail "the previous release did not store the secret"
  run read_back "$SECRET"
  assert_output "$VALUE"
}

@test "started again from this build on the same volume, OpenBao is up and sealed" {
  run kubectl -n "$NS" delete pod "$NAME" --wait=true --timeout=120s
  assert_success
  run deploy "$NEW" "$TIMEOUT"
  assert_success
  run image
  assert_output "$NEW"
  run --separate-stderr sealed
  assert_output true
}

@test "this build unseals with the previous release's key and reads back the secret" {
  run unseal
  assert_success
  # Unsealed, the single raft node elects itself leader before it serves.
  eventually "$TIMEOUT" has "$SECRET" "$VALUE" ||
    fail "this build did not read back the secret the previous release wrote (got: $(read_back "$SECRET"))"
}

@test "this build takes a new write" {
  run bao kv put "$SECRET-after" answer=written-by-this-build
  assert_success
  run read_back "$SECRET-after"
  assert_output written-by-this-build
}
