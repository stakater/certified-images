#!/usr/bin/env bash
# Functional test for function-environment-configs (ADR-010,
# docs/planning/t1-proven-images.md). Run by scripts/smoke-test.sh once
# scripts/xpkg-smoke.sh has Crossplane install the package.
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
# removed at the end.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
KCL=${FUNCTION_KCL_IMAGE:?FUNCTION_KCL_IMAGE must be set (tools.env): the function that makes the resources}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HELPER=envconfig-helper-kcl
VALUE="value-$(date +%s)"

cleanup() {
  kubectl -n "$NS" delete envconfigsmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io envconfig-smoke-with envconfig-smoke-without --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io envconfigsmokes.smoke.stakater.com --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete environmentconfig.apiextensions.crossplane.io envconfig-smoke --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete clusterrole envconfig-smoke-configmaps --ignore-not-found --wait=false >/dev/null 2>&1 || true
  "$ROOT/scripts/functional-helper-function.sh" remove "$HELPER" || true
}
trap cleanup EXIT

if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-environment-configs -o name 2>/dev/null | grep -q .; then
  echo "FAIL - no function-environment-configs pod in namespace $NS" >&2
  exit 1
fi
"$ROOT/scripts/functional-helper-function.sh" install "$HELPER" "$KCL"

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
  name: envconfig-smoke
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
  name: envconfig-smoke-with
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
                name: envconfig-smoke
$(kcl_step)
---
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: envconfig-smoke-without
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: EnvConfigSmoke
  mode: Pipeline
  pipeline:
$(kcl_step)
YAML

kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/envconfigsmokes.smoke.stakater.com \
  --for=condition=Established --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
  echo "FAIL - Crossplane did not establish the test's composite resource definition within ${TIMEOUT}s" >&2
  exit 1
}

# The new API may take a moment to be served.
deadline=$(($(date +%s) + TIMEOUT))
until kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<'YAML'; do
apiVersion: smoke.stakater.com/v1alpha1
kind: EnvConfigSmoke
metadata:
  name: with
spec:
  crossplane:
    compositionRef:
      name: envconfig-smoke-with
---
apiVersion: smoke.stakater.com/v1alpha1
kind: EnvConfigSmoke
metadata:
  name: without
spec:
  crossplane:
    compositionRef:
      name: envconfig-smoke-without
YAML
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - could not create the test's composite resources within ${TIMEOUT}s" >&2
    exit 1
  fi
  sleep 2
done

# value <name>: what the ConfigMap of that composite resource holds, once it exists
value() {
  local deadline got
  deadline=$(($(date +%s) + TIMEOUT * 2))
  while :; do
    got=$(kubectl -n "$NS" get configmap "envconfig-$1" -o jsonpath='{.data.fromEnvironment}' 2>/dev/null || true)
    if [ -n "$got" ]; then
      printf '%s' "$got"
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "FAIL - the composition '$1' did not make its ConfigMap within $((TIMEOUT * 2))s" >&2
      kubectl -n "$NS" get envconfigsmokes.smoke.stakater.com "$1" -o json |
        jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
      kubectl -n "$NS" logs -l pkg.crossplane.io/function=function-environment-configs --tail=15 >&2 || true
      return 1
    fi
    sleep 3
  done
}

without=$(value without)
if [ "$without" != "none" ]; then
  echo "FAIL - control: without function-environment-configs the next step still saw '$without', expected 'none'" >&2
  exit 1
fi
echo "ok   - control: without the function, the next step finds nothing in the environment"

with=$(value with)
if [ "$with" != "$VALUE" ]; then
  echo "FAIL - the next step should have been handed '$VALUE' from the EnvironmentConfig, it saw '$with'" >&2
  exit 1
fi
echo "ok   - the function selected the EnvironmentConfig and handed its data on: the next step saw '$with'"
