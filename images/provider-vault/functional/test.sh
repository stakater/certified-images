#!/usr/bin/env bash
# Functional test for provider-vault (ADR-010, docs/planning/t1-proven-images.md).
# Run by scripts/smoke-test.sh once scripts/xpkg-smoke.sh has Crossplane
# install the package.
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
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
IMAGE=${OPENBAO_IMAGE:?OPENBAO_IMAGE must be set (tools.env): the OpenBao the provider is tested against}
uid=${TEST_RUN_AS_USER:-}
TOKEN=functional-root

if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-vault -o name 2>/dev/null | grep -q .; then
  echo "FAIL - no provider-vault pod in namespace $NS" >&2
  exit 1
fi

# The server: one pod and a Service, under restricted pod security.
jq -n --arg image "$IMAGE" --arg uid "$uid" --arg token "$TOKEN" '{ apiVersion: "v1", kind: "List", items: [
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
  echo "FAIL - the OpenBao server the provider is tested against did not start" >&2
  kubectl -n "$NS" logs openbao --tail=15 >&2 || true
  exit 1
}

# engines: the secrets engines the server has, as "path type" lines.
engines() {
  kubectl -n "$NS" exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$TOKEN" \
    /usr/bin/bao secrets list -format=json | jq -r 'to_entries[] | "\(.key) \(.value.type)"'
}
before=$(engines) || {
  echo "FAIL - could not ask the OpenBao server for its secrets engines" >&2
  exit 1
}
if printf '%s\n' "$before" | grep -q '^made-by-provider/ '; then
  echo "FAIL - control: the secrets engine exists before the provider was asked for it" >&2
  exit 1
fi
echo "ok   - control: the server has no secrets engine at made-by-provider/ yet"

# A provider with hundreds of resource kinds has its CRDs created a while
# after Crossplane reports it healthy. Wait for the ones this test uses.
deadline=$(($(date +%s) + TIMEOUT * 3))
for crd in mounts.vault.vault.m.upbound.io providerconfigs.vault.m.upbound.io; do
  until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "FAIL - the provider's Mount kind ($crd) was not available within $((TIMEOUT * 3))s" >&2
      exit 1
    fi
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

mount=mounts.vault.vault.m.upbound.io/functional
for condition in Synced Ready; do
  kubectl -n "$NS" wait "$mount" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "FAIL - the Mount did not become $condition within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" get "$mount" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-vault --tail=15 >&2 || true
    exit 1
  }
done
after=$(engines)
if ! printf '%s\n' "$after" | grep -qx 'made-by-provider/ kv'; then
  echo "FAIL - the server does not list a kv secrets engine at made-by-provider/. It lists:" >&2
  printf '%s\n' "$after" | sed 's/^/  /' >&2
  exit 1
fi
echo "ok   - the provider enabled the secrets engine: the server lists made-by-provider/ (kv); the Mount is Synced and Ready"

kubectl -n "$NS" delete "$mount" --timeout="$((TIMEOUT * 2))s" >/dev/null
deadline=$(($(date +%s) + TIMEOUT))
while engines | grep -q '^made-by-provider/ '; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - the secrets engine is still there ${TIMEOUT}s after its Mount was deleted" >&2
    exit 1
  fi
  sleep 2
done
echo "ok   - deleting the Mount disabled the secrets engine"
