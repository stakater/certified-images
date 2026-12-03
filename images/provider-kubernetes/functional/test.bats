#!/usr/bin/env bats
# Functional test for provider-kubernetes (ADR-010), in bats (story T.2,
# SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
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
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export OBJECT=objects.kubernetes.m.crossplane.io/functional
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

gone() { ! kubectl -n "$NS" get configmap made-by-provider >/dev/null 2>&1; }

@test "control: the ConfigMap does not exist yet" {
  run kubectl -n "$NS" get configmap made-by-provider
  assert_failure
}

@test "the provider created the ConfigMap it was asked for; the Object is Synced and Ready" {
  sa=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-kubernetes \
    -o jsonpath='{.items[0].spec.serviceAccountName}' 2>/dev/null || true)
  [ -n "$sa" ] || fail "no provider-kubernetes pod in namespace $NS"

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

  for condition in Synced Ready; do
    run kubectl -n "$NS" wait "$OBJECT" --for="condition=$condition" --timeout="${TIMEOUT}s"
    if [ "$status" -ne 0 ]; then
      echo "the Object did not become $condition within ${TIMEOUT}s" >&2
      kubectl -n "$NS" get "$OBJECT" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    fi
    assert_success
  done
  run kubectl -n "$NS" get configmap made-by-provider -o jsonpath='{.data.hello}'
  assert_output world
}

@test "deleting the Object deleted the ConfigMap" {
  kubectl -n "$NS" delete "$OBJECT" --timeout="${TIMEOUT}s" >/dev/null
  eventually "$TIMEOUT" gone || fail "the ConfigMap is still there ${TIMEOUT}s after its Object was deleted"
}
