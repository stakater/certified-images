#!/usr/bin/env bash
# Functional test for provider-kubernetes (docs/planning/f1-functional-tests.md).
# Run by scripts/smoke-test.sh once scripts/xpkg-smoke.sh has Crossplane
# install the package.
#
# Proves the provider does its job, which is to make the Kubernetes objects it
# is asked for:
#   - given an Object that holds a ConfigMap, it creates that ConfigMap with
#     the data asked for, and reports the Object Synced and Ready;
#   - when the Object is deleted, it deletes the ConfigMap.
# Control: the ConfigMap does not exist before the Object does, so finding it
# afterwards is the provider's doing.
#
# The provider acts with its own service account ("InjectedIdentity"), which
# is given rights on ConfigMaps in this namespace only.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}

if kubectl -n "$NS" get configmap made-by-provider >/dev/null 2>&1; then
  echo "FAIL - control: the ConfigMap exists before the provider was asked for it" >&2
  exit 1
fi
echo "ok   - control: the ConfigMap does not exist yet"

sa=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-kubernetes \
  -o jsonpath='{.items[0].spec.serviceAccountName}' 2>/dev/null || true)
if [ -z "$sa" ]; then
  echo "FAIL - no provider-kubernetes pod in namespace $NS" >&2
  exit 1
fi

jq -n --arg ns "$NS" --arg sa "$sa" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role",
    metadata: { name: "functional-configmaps", namespace: $ns },
    rules: [ { apiGroups: [""], resources: ["configmaps"], verbs: ["*"] } ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
    metadata: { name: "functional-configmaps", namespace: $ns },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "functional-configmaps" },
    subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] },
  { apiVersion: "kubernetes.m.crossplane.io/v1alpha1", kind: "ProviderConfig",
    metadata: { name: "in-cluster", namespace: $ns },
    spec: { credentials: { source: "InjectedIdentity" } } },
  { apiVersion: "kubernetes.m.crossplane.io/v1alpha1", kind: "Object",
    metadata: { name: "functional", namespace: $ns },
    spec: {
      providerConfigRef: { name: "in-cluster", kind: "ProviderConfig" },
      forProvider: { manifest: {
        apiVersion: "v1", kind: "ConfigMap",
        metadata: { name: "made-by-provider", namespace: $ns },
        data: { hello: "world" } } } } }
] }' | kubectl apply -f - >/dev/null

object=objects.kubernetes.m.crossplane.io/functional
for condition in Synced Ready; do
  kubectl -n "$NS" wait "$object" --for="condition=$condition" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "FAIL - the Object did not become $condition within ${TIMEOUT}s" >&2
    kubectl -n "$NS" get "$object" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    exit 1
  }
done
value=$(kubectl -n "$NS" get configmap made-by-provider -o jsonpath='{.data.hello}' 2>/dev/null || true)
if [ "$value" != "world" ]; then
  echo "FAIL - the ConfigMap the provider was asked for has hello='$value', expected 'world'" >&2
  exit 1
fi
echo "ok   - the provider created the ConfigMap it was asked for; the Object is Synced and Ready"

kubectl -n "$NS" delete "$object" --timeout="${TIMEOUT}s" >/dev/null
deadline=$(($(date +%s) + TIMEOUT))
while kubectl -n "$NS" get configmap made-by-provider >/dev/null 2>&1; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - the ConfigMap is still there ${TIMEOUT}s after its Object was deleted" >&2
    exit 1
  fi
  sleep 2
done
echo "ok   - deleting the Object deleted the ConfigMap"
