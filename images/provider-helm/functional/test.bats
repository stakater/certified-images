#!/usr/bin/env bats
# Functional test for provider-helm (ADR-010, docs/planning/f1-functional-tests.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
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
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export REGISTRY=xpkg-smoke-registry # started by scripts/xpkg-smoke.sh
  export RELEASE=releases.helm.m.crossplane.io/functional
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# The ConfigMap is gone: the API server says NotFound, not just any error.
configmap_gone() { kubectl -n "$NS" get configmap made-by-helm 2>&1 | grep -q NotFound; }

@test "control: the chart's ConfigMap does not exist yet" {
  run kubectl -n "$NS" get configmap made-by-helm
  assert_failure
  assert_output --partial NotFound
}

@test "the provider installed the chart; the Release is Synced and Ready" {
  sa=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-helm \
    -o jsonpath='{.items[0].spec.serviceAccountName}' 2>/dev/null || true)
  [ -n "$sa" ] || fail "no provider-helm pod in namespace $NS"

  # The chart.
  work=$BATS_FILE_TMPDIR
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
  " <"$work/smoke-0.1.0.tgz" || fail "could not store the test chart in the namespace's registry"
  blob="/v2/charts/smoke/blobs"
  kubectl get --raw "/api/v1/namespaces/$NS/pods/$REGISTRY:5000/proxy$blob/sha256:$sum" >/dev/null ||
    fail "the namespace's registry does not serve the test chart"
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

  for condition in Synced Ready; do
    kubectl -n "$NS" wait "$RELEASE" --for="condition=$condition" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
      kubectl -n "$NS" get "$RELEASE" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
      kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-helm --tail=15 >&2 || true
      fail "the Release did not become $condition within ${TIMEOUT}s"
    }
  done
  run kubectl -n "$NS" get configmap made-by-helm -o jsonpath='{.data.hello}'
  assert_success
  assert_output world
}

@test "deleting the Release uninstalled the chart" {
  kubectl -n "$NS" delete "$RELEASE" --timeout="${TIMEOUT}s" >/dev/null
  eventually "$TIMEOUT" configmap_gone ||
    fail "the chart's ConfigMap is still there ${TIMEOUT}s after its Release was deleted"
}
