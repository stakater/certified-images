#!/usr/bin/env bats
# Functional test for function-kcl (ADR-010, story K.1), in bats (story T.2,
# SA-9844). Same scenarios as the bash version. Run by scripts/smoke-test.sh,
# through functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh
# has Crossplane install the package.
#
# Proves two things:
#   1. The function does its job: a composition whose only step is this
#      function, with a KCL program, produces the ConfigMap the program
#      describes. The program computes the value (upper-case, and 6 * 7), so a
#      right answer means the KCL engine ran it.
#   2. The engine it ran is the one built here: the engine the function wrote
#      to KCL_LIB_HOME and loaded has the SHA-256 recorded in the image at
#      build time, and not the SHA-256 of upstream's prebuilt engine.
# Control: the ConfigMap does not exist before the composite resource does.
#
# It has to create three cluster-wide objects (a composite resource
# definition, a composition, and a ClusterRole that lets Crossplane manage
# ConfigMaps). They are named after this test and removed at the end, and
# the end waits until they are gone, so the next run starts without them.
# The composite resource is named per run, and the KCL program names the
# ConfigMap after it, so the test can run again in the same namespace
# (scripts/smoke-test.sh does, T.2, SA-9845) and the control checks this
# run's ConfigMap, not the last run's.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  # kcl-lang.io/lib v0.13.2, go/lib/linux-amd64/libkcl.so, as upstream ships
  # it (from the Go module proxy, 2026-12-02).
  export UPSTREAM_ENGINE=a706336b3bc79fd3756371c48c11e39c681390c63791cf63f3c987b519e53abf
  XR=functional-$(date +%s)$RANDOM
  export XR CM=made-by-kcl-$XR
}

teardown_file() {
  kubectl -n "$NS" delete kclsmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "$CM" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io kcl-smoke --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io kclsmokes.smoke.stakater.com --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete clusterrole kcl-smoke-configmaps --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

fn_pod() { kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-kcl -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true; }
greeting() { kubectl -n "$NS" get configmap "$CM" -o jsonpath='{.data.greeting}' 2>/dev/null || true; }
has_greeting() { [ -n "$(greeting)" ]; }

apply_definitions() {
  kubectl apply -f - >/dev/null <<'YAML'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: kcl-smoke-configmaps
  labels:
    rbac.crossplane.io/aggregate-to-crossplane: "true"
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["*"]
---
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: kclsmokes.smoke.stakater.com
spec:
  scope: Namespaced
  group: smoke.stakater.com
  names:
    kind: KclSmoke
    plural: kclsmokes
  versions:
    - name: v1alpha1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                greeting:
                  type: string
---
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: kcl-smoke
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: KclSmoke
  mode: Pipeline
  pipeline:
    - step: kcl
      functionRef:
        name: function-kcl
      input:
        apiVersion: krm.kcl.dev/v1alpha1
        kind: KCLInput
        spec:
          source: |
            oxr = option("params").oxr
            items = [{
                apiVersion: "v1"
                kind: "ConfigMap"
                metadata: {
                    name: "made-by-kcl-" + oxr.metadata.name
                    annotations: {
                        "krm.kcl.dev/composition-resource-name": "configmap"
                    }
                }
                data: {
                    greeting: oxr.spec.greeting.upper() + "-" + str(6 * 7)
                }
            }]
YAML
}

apply_composite() {
  kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<YAML
apiVersion: smoke.stakater.com/v1alpha1
kind: KclSmoke
metadata:
  name: $XR
spec:
  greeting: hello
YAML
}

@test "control: the ConfigMap does not exist yet" {
  run kubectl -n "$NS" get configmap "$CM"
  assert_failure
  assert_output --partial NotFound
}

@test "the function ran the KCL program: the composition produced the ConfigMap with the computed value" {
  pod=$(fn_pod)
  [ -n "$pod" ] || fail "no function-kcl pod in namespace $NS"
  apply_definitions
  kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/kclsmokes.smoke.stakater.com \
    --for=condition=Established --timeout="${TIMEOUT}s" >/dev/null 2>&1 ||
    fail "Crossplane did not establish the test's composite resource definition within ${TIMEOUT}s"
  # The new API may take a moment to be served.
  eventually "$TIMEOUT" apply_composite || fail "could not create the test's composite resource within ${TIMEOUT}s"
  eventually $((TIMEOUT * 2)) has_greeting || {
    kubectl -n "$NS" get kclsmokes.smoke.stakater.com "$XR" -o json |
      jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 8 >&2 || true
    kubectl -n "$NS" logs "$pod" --tail=20 >&2 || true
    fail "the composition did not produce the ConfigMap within $((TIMEOUT * 2))s"
  }
  run greeting
  assert_output HELLO-42
}

@test "the engine it loaded is the one built here, not upstream's prebuilt one" {
  pod=$(fn_pod)
  recorded=$(kubectl -n "$NS" exec "$pod" -- cat /licenses/libkcl.so.sha256 2>/dev/null | tr -d '[:space:]' || true)
  loaded=$(kubectl -n "$NS" exec "$pod" -- sha256sum /tmp/libkcl.so 2>/dev/null | cut -d' ' -f1 || true)
  assert_regex "$recorded" '^[a-f0-9]{64}$'
  assert_regex "$loaded" '^[a-f0-9]{64}$'
  assert_equal "$loaded" "$recorded"
  assert_not_equal "$loaded" "$UPSTREAM_ENGINE"
  echo "# the engine loaded: $loaded" >&3
}
