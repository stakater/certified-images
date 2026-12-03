#!/usr/bin/env bats
# Functional test for function-environment-configs (ADR-010,
# docs/planning/t1-proven-images.md), in bats (story T.2, SA-9844). Same
# scenarios as the bash version. Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package.
#
# The function's job: pick EnvironmentConfigs and hand their data to the
# functions after it in the pipeline. It makes nothing itself, so it is tested
# next to a function that does: our own function-kcl (FUNCTION_KCL_IMAGE in
# tools.env), which writes what it was handed into a ConfigMap.
#
#   - An EnvironmentConfig holds a value made up for this run.
#   - The pipeline: function-environment-configs selects it by name, then KCL
#     copies the value it finds in the pipeline's environment into a ConfigMap.
#   - The ConfigMap must hold exactly that value.
# Control: a second composite resource runs the same KCL step without
# function-environment-configs before it. Its ConfigMap must say "none".
#
# It creates cluster-wide objects (an EnvironmentConfig, a definition, two
# compositions, a ClusterRole, the helper function), named after this test and
# removed at the end; the end waits until they are gone. The EnvironmentConfig,
# the compositions and the composite resources carry a suffix unique to this
# run, so the test can run again in the same namespace (scripts/smoke-test.sh
# does, T.2, SA-9845) and reads only what this run made.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export KCL=${FUNCTION_KCL_IMAGE:?FUNCTION_KCL_IMAGE must be set (tools.env): the function that makes the resources}
  export ROOT="$BATS_TEST_DIRNAME/../../.."
  export HELPER=envconfig-helper-kcl
  VALUE="value-$(date +%s)"
  RUN=$(date +%s)$RANDOM
  export VALUE RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"

  if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-environment-configs -o name 2>/dev/null | grep -q .; then
    echo "no function-environment-configs pod in namespace $NS" >&2
    return 1
  fi
  # Its "ok" line becomes a note: bats allows only its own case lines in TAP.
  helper=$("$ROOT/scripts/functional-helper-function.sh" install "$HELPER" "$KCL")
  echo "# ${helper#ok   - }" >&3
  apply_definitions
  kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/envconfigsmokes.smoke.stakater.com \
    --for=condition=Established --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "Crossplane did not establish the test's composite resource definition within ${TIMEOUT}s" >&2
    return 1
  }
  # The new API may take a moment to be served.
  eventually "$TIMEOUT" apply_composites || {
    echo "could not create the test's composite resources within ${TIMEOUT}s" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete envconfigsmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "envconfig-with-$RUN" "envconfig-without-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io "envconfig-smoke-with-$RUN" "envconfig-smoke-without-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io envconfigsmokes.smoke.stakater.com --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete environmentconfig.apiextensions.crossplane.io "envconfig-smoke-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete clusterrole envconfig-smoke-configmaps --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  "$ROOT/scripts/functional-helper-function.sh" remove "$HELPER" || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"
}

# kcl_step: the pipeline step that writes what the environment holds into a ConfigMap
kcl_step() {
  cat <<YAML
    - step: write
      functionRef:
        name: $HELPER
      input:
        apiVersion: krm.kcl.dev/v1alpha1
        kind: KCLInput
        spec:
          source: |
            oxr = option("params").oxr
            ctx = option("params").ctx or {}
            env = ctx["apiextensions.crossplane.io/environment"] or {}
            items = [{
                apiVersion: "v1"
                kind: "ConfigMap"
                metadata: {
                    name: "envconfig-" + oxr.metadata.name
                    annotations: {
                        "krm.kcl.dev/composition-resource-name": "configmap"
                    }
                }
                data: {fromEnvironment: env.greeting or "none"}
            }]
YAML
}

apply_definitions() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: envconfig-smoke-configmaps
  labels:
    rbac.crossplane.io/aggregate-to-crossplane: "true"
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["*"]
---
apiVersion: apiextensions.crossplane.io/v1beta1
kind: EnvironmentConfig
metadata:
  name: envconfig-smoke-$RUN
data:
  greeting: $VALUE
---
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: envconfigsmokes.smoke.stakater.com
spec:
  scope: Namespaced
  group: smoke.stakater.com
  names:
    kind: EnvConfigSmoke
    plural: envconfigsmokes
  versions:
    - name: v1alpha1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
---
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: envconfig-smoke-with-$RUN
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: EnvConfigSmoke
  mode: Pipeline
  pipeline:
    - step: select
      functionRef:
        name: function-environment-configs
      input:
        apiVersion: environmentconfigs.fn.crossplane.io/v1beta1
        kind: Input
        spec:
          environmentConfigs:
            - type: Reference
              ref:
                name: envconfig-smoke-$RUN
$(kcl_step)
---
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: envconfig-smoke-without-$RUN
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: EnvConfigSmoke
  mode: Pipeline
  pipeline:
$(kcl_step)
YAML
}

apply_composites() {
  kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<YAML
apiVersion: smoke.stakater.com/v1alpha1
kind: EnvConfigSmoke
metadata:
  name: with-$RUN
spec:
  crossplane:
    compositionRef:
      name: envconfig-smoke-with-$RUN
---
apiVersion: smoke.stakater.com/v1alpha1
kind: EnvConfigSmoke
metadata:
  name: without-$RUN
spec:
  crossplane:
    compositionRef:
      name: envconfig-smoke-without-$RUN
YAML
}

# value <name>: what the ConfigMap of that composite resource holds, once it exists
value() { kubectl -n "$NS" get configmap "envconfig-$1" -o jsonpath='{.data.fromEnvironment}' 2>/dev/null || true; }
has_value() { [ -n "$(value "$1")" ]; }
wait_value() { # <name>: fail, saying why, unless the ConfigMap is made in time
  eventually $((TIMEOUT * 2)) has_value "$1" && return 0
  kubectl -n "$NS" get envconfigsmokes.smoke.stakater.com "$1" -o json |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l pkg.crossplane.io/function=function-environment-configs --tail=15 >&2 || true
  fail "the composition '$1' did not make its ConfigMap within $((TIMEOUT * 2))s"
}

@test "control: without the function, the next step finds nothing in the environment" {
  wait_value "without-$RUN"
  run value "without-$RUN"
  assert_output none
}

@test "the function selected the EnvironmentConfig and handed its data on to the next step" {
  wait_value "with-$RUN"
  run value "with-$RUN"
  assert_output "$VALUE"
  echo "# the next step saw '$output'" >&3
}
