#!/usr/bin/env bash
# Functional test for provider-helm (docs/planning/f1-functional-tests.md).
# Run by scripts/smoke-test.sh once scripts/xpkg-smoke.sh has Crossplane
# install the package.
#
# Proves the provider does its job, which is to install Helm charts:
#   - given a Release that names a chart, it installs the chart: the
#     ConfigMap the chart holds appears, and the Release is Synced and Ready;
#   - when the Release is deleted, it uninstalls the chart.
# Control: the ConfigMap does not exist before the Release does.
#
# The chart is made here (one ConfigMap) and needs no internet: it is stored
# as a blob in the registry the smoke test already runs in this namespace
# (written with kubectl exec), and the provider downloads it over HTTP.
#
# The provider acts with its own service account ("InjectedIdentity"), which
# is given rights on ConfigMaps and Secrets (where Helm keeps a release) in
# this namespace only.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
REGISTRY=xpkg-smoke-registry # started by scripts/xpkg-smoke.sh

if kubectl -n "$NS" get configmap made-by-helm >/dev/null 2>&1; then
  echo "FAIL - control: the ConfigMap exists before the provider was asked for it" >&2
  exit 1
fi
echo "ok   - control: the chart's ConfigMap does not exist yet"

sa=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-helm \
  -o jsonpath='{.items[0].spec.serviceAccountName}' 2>/dev/null || true)
if [ -z "$sa" ]; then
  echo "FAIL - no provider-helm pod in namespace $NS" >&2
  exit 1
fi

# The chart.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/smoke/templates"
printf 'apiVersion: v2\nname: smoke\nversion: 0.1.0\n' >"$work/smoke/Chart.yaml"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: made-by-helm\ndata:\n  hello: world\n' >"$work/smoke/templates/configmap.yaml"
tar -czf "$work/smoke-0.1.0.tgz" -C "$work" smoke
if command -v sha256sum >/dev/null; then
  sum=$(sha256sum "$work/smoke-0.1.0.tgz" | cut -d' ' -f1)
else
  sum=$(shasum -a 256 "$work/smoke-0.1.0.tgz" | cut -d' ' -f1)
fi
# Put the chart where the registry keeps a blob and say the repository
# "charts/smoke" has it. Written into the registry's storage directly: its
# upload API takes two requests, and kubectl can make only the first.
store=/var/lib/registry/docker/registry/v2
prefix=$(printf '%s' "$sum" | cut -c1-2)
kubectl -n "$NS" exec -i "$REGISTRY" -- sh -c "
  set -e
  mkdir -p $store/blobs/sha256/$prefix/$sum $store/repositories/charts/smoke/_layers/sha256/$sum
  cat >$store/blobs/sha256/$prefix/$sum/data
  printf '%s' sha256:$sum >$store/repositories/charts/smoke/_layers/sha256/$sum/link
" <"$work/smoke-0.1.0.tgz" || {
  echo "FAIL - could not store the test chart in the namespace's registry" >&2
  exit 1
}
blob="/v2/charts/smoke/blobs"
kubectl get --raw "/api/v1/namespaces/$NS/pods/$REGISTRY:5000/proxy$blob/sha256:$sum" >/dev/null || {
  echo "FAIL - the namespace's registry does not serve the test chart" >&2
  exit 1
}
ip=$(kubectl -n "$NS" get service "$REGISTRY" -o jsonpath='{.spec.clusterIP}')
url="http://$ip:5000$blob/sha256:$sum"

jq -n --arg ns "$NS" --arg sa "$sa" --arg url "$url" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role",
    metadata: { name: "functional-helm", namespace: $ns },
    rules: [ { apiGroups: [""], resources: ["configmaps", "secrets"], verbs: ["*"] } ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
    metadata: { name: "functional-helm", namespace: $ns },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "functional-helm" },
    subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] },
  { apiVersion: "helm.m.crossplane.io/v1beta1", kind: "ProviderConfig",
    metadata: { name: "in-cluster", namespace: $ns },
    spec: { credentials: { source: "InjectedIdentity" } } },
  { apiVersion: "helm.m.crossplane.io/v1beta1", kind: "Release",
    metadata: { name: "functional", namespace: $ns },
    spec: {
      providerConfigRef: { name: "in-cluster", kind: "ProviderConfig" },
      # The namespace exists, and the provider has no right to create one.
      forProvider: { namespace: $ns, skipCreateNamespace: true, chart: { name: "smoke", url: $url } } } }
] }' | kubectl apply -f - >/dev/null

release=releases.helm.m.crossplane.io/functional
for condition in Synced Ready; do
  kubectl -n "$NS" wait "$release" --for="condition=$condition" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "FAIL - the Release did not become $condition within ${TIMEOUT}s" >&2
    kubectl -n "$NS" get "$release" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-helm --tail=15 >&2 || true
    exit 1
  }
done
value=$(kubectl -n "$NS" get configmap made-by-helm -o jsonpath='{.data.hello}' 2>/dev/null || true)
if [ "$value" != "world" ]; then
  echo "FAIL - the chart's ConfigMap has hello='$value', expected 'world'" >&2
  exit 1
fi
echo "ok   - the provider installed the chart; the Release is Synced and Ready"

kubectl -n "$NS" delete "$release" --timeout="${TIMEOUT}s" >/dev/null
deadline=$(($(date +%s) + TIMEOUT))
while kubectl -n "$NS" get configmap made-by-helm >/dev/null 2>&1; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - the chart's ConfigMap is still there ${TIMEOUT}s after its Release was deleted" >&2
    exit 1
  fi
  sleep 2
done
echo "ok   - deleting the Release uninstalled the chart"
