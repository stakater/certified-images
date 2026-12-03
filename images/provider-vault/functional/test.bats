#!/usr/bin/env bats
# Functional test for provider-vault (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# Proves the provider does its job, which is to configure a Vault or OpenBao
# server from Kubernetes resources. The server is our own OpenBao build
# (OPENBAO_IMAGE in tools.env), in development mode, in this namespace:
#   - given a Mount, the provider enables that secrets engine: the server
#     itself lists it, with the type asked for, and the Mount is Synced and
#     Ready;
#   - when the Mount is deleted, the provider disables the engine.
# Control: the server does not list the engine before the Mount exists.
#
# The token is the development server's own, made up for this test.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export TOKEN=functional-root
  export MOUNT=mounts.vault.vault.m.upbound.io/functional
  local image=${OPENBAO_IMAGE:?OPENBAO_IMAGE must be set (tools.env): the OpenBao the provider is tested against}
  local uid=${TEST_RUN_AS_USER:-}

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-vault -o name 2>/dev/null | grep -q . || {
    echo "no provider-vault pod in namespace $NS" >&2
    return 1
  }

  # The server: one pod and a Service, under restricted pod security.
  jq -n --arg image "$image" --arg uid "$uid" --arg token "$TOKEN" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "openbao", labels: { "stakater.com/functional": "openbao" } },
      spec: {
        automountServiceAccountToken: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ {
          name: "openbao", image: $image,
          args: [ "server", "-dev", "-dev-no-store-token", "-dev-listen-address=0.0.0.0:8200", "-dev-root-token-id=" + $token ],
          ports: [ { containerPort: 8200 } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/v1/sys/health", port: 8200 }, periodSeconds: 2 }
        } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "openbao" },
      spec: { selector: { "stakater.com/functional": "openbao" }, ports: [ { port: 8200 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready pod/openbao --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "the OpenBao server the provider is tested against did not start" >&2
    kubectl -n "$NS" logs openbao --tail=15 >&2 || true
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# engines: the secrets engines the server has, as "path type" lines. Fails if
# the server does not answer.
engines() {
  local json
  json=$(kubectl -n "$NS" exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$TOKEN" \
    /usr/bin/bao secrets list -format=json) || return 1
  jq -r 'to_entries[] | "\(.key) \(.value.type)"' <<<"$json"
}
# The server answers, and does not list the engine.
engine_gone() {
  local e
  e=$(engines) || return 1
  ! grep -q '^made-by-provider/ ' <<<"$e"
}

@test "control: the server has no secrets engine at made-by-provider/ yet" {
  run engines
  assert_success
  refute_line --regexp '^made-by-provider/ '
}

@test "the provider enabled the secrets engine: the server lists made-by-provider/ (kv); the Mount is Synced and Ready" {
  # A provider with hundreds of resource kinds has its CRDs created a while
  # after Crossplane reports it healthy. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in mounts.vault.vault.m.upbound.io providerconfigs.vault.m.upbound.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] ||
        fail "the provider's Mount kind ($crd) was not available within $((TIMEOUT * 3))s"
      sleep 3
    done
  done

  jq -n --arg ns "$NS" --arg token "$TOKEN" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: "functional-vault-credentials", namespace: $ns },
      stringData: { credentials: ({ token: $token } | tojson) } },
    { apiVersion: "vault.m.upbound.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        address: ("http://openbao." + $ns + ".svc:8200"),
        credentials: { source: "Secret", secretRef: { name: "functional-vault-credentials", namespace: $ns, key: "credentials" } } } },
    { apiVersion: "vault.vault.m.upbound.io/v1alpha1", kind: "Mount",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { path: "made-by-provider", type: "kv", description: "made by provider-vault in a test" } } }
  ] }' | kubectl apply -f - >/dev/null

  for condition in Synced Ready; do
    kubectl -n "$NS" wait "$MOUNT" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      kubectl -n "$NS" get "$MOUNT" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
      kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-vault --tail=15 >&2 || true
      fail "the Mount did not become $condition within $((TIMEOUT * 2))s"
    }
  done
  run engines
  assert_success
  assert_line 'made-by-provider/ kv'
}

@test "deleting the Mount disabled the secrets engine" {
  kubectl -n "$NS" delete "$MOUNT" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" engine_gone ||
    fail "the secrets engine is still there (or the server does not answer) ${TIMEOUT}s after its Mount was deleted"
}
