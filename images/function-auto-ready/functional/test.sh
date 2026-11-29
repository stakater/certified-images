#!/usr/bin/env bash
# Functional test for function-auto-ready (ADR-010, docs/planning/t1-proven-images.md).
# Run by scripts/smoke-test.sh once scripts/xpkg-smoke.sh has Crossplane
# install the package.
#
# The function's job: mark the resources a composition made as ready once
# they are, so that the composite resource becomes Ready. It makes nothing
# itself, so it is tested next to a function that does: our own function-kcl
# (FUNCTION_KCL_IMAGE in tools.env), which makes one ConfigMap.
#
# Two composite resources of the same kind, with the same KCL step:
#   - "with": the pipeline ends with function-auto-ready. It must become Ready.
#   - "without" (the control): no function-auto-ready. Its ConfigMap is made
#     all the same, and it must NOT become Ready.
# So Ready is this function's doing and nothing else's.
#
# It creates cluster-wide objects (a definition, two compositions, a
# ClusterRole, the helper function), named after this test and removed at the end.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
KCL=${FUNCTION_KCL_IMAGE:?FUNCTION_KCL_IMAGE must be set (tools.env): the function that makes the resources}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HELPER=autoready-helper-kcl

cleanup() {
  kubectl -n "$NS" delete autoreadysmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io autoready-smoke-with autoready-smoke-without --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io autoreadysmokes.smoke.stakater.com --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete clusterrole autoready-smoke-configmaps --ignore-not-found --wait=false >/dev/null 2>&1 || true
  "$ROOT/scripts/functional-helper-function.sh" remove "$HELPER" || true
}
trap cleanup EXIT

if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-auto-ready -o name 2>/dev/null | grep -q .; then
  echo "FAIL - no function-auto-ready pod in namespace $NS" >&2
  exit 1
fi
"$ROOT/scripts/functional-helper-function.sh" install "$HELPER" "$KCL"

# kcl_step <ConfigMap name>: the pipeline step that makes one ConfigMap
kcl_step() {
  cat <<YAML
    - step: make
      functionRef:
        name: $HELPER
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
                    name: "autoready-" + oxr.metadata.name
                    annotations: {
                        "krm.kcl.dev/composition-resource-name": "configmap"
                    }
                }
                data: {made: "yes"}
            }]
YAML
}

kubectl apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: autoready-smoke-configmaps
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
  name: autoreadysmokes.smoke.stakater.com
spec:
  scope: Namespaced
  group: smoke.stakater.com
  names:
    kind: AutoReadySmoke
    plural: autoreadysmokes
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
  name: autoready-smoke-with
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: AutoReadySmoke
  mode: Pipeline
  pipeline:
$(kcl_step)
    - step: ready
      functionRef:
        name: function-auto-ready
---
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: autoready-smoke-without
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: AutoReadySmoke
  mode: Pipeline
  pipeline:
$(kcl_step)
YAML

kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/autoreadysmokes.smoke.stakater.com \
  --for=condition=Established --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
  echo "FAIL - Crossplane did not establish the test's composite resource definition within ${TIMEOUT}s" >&2
  exit 1
}

# The new API may take a moment to be served.
deadline=$(($(date +%s) + TIMEOUT))
until kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<'YAML'; do
apiVersion: smoke.stakater.com/v1alpha1
kind: AutoReadySmoke
metadata:
  name: with
spec:
  crossplane:
    compositionRef:
      name: autoready-smoke-with
---
apiVersion: smoke.stakater.com/v1alpha1
kind: AutoReadySmoke
metadata:
  name: without
spec:
  crossplane:
    compositionRef:
      name: autoready-smoke-without
YAML
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - could not create the test's composite resources within ${TIMEOUT}s" >&2
    exit 1
  fi
  sleep 2
done

describe() { # <name>: why a composite resource is in the state it is in
  kubectl -n "$NS" get autoreadysmokes.smoke.stakater.com "$1" -o json |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
}

# Both pipelines must have run: both ConfigMaps exist.
deadline=$(($(date +%s) + TIMEOUT * 2))
until kubectl -n "$NS" get configmap autoready-with autoready-without >/dev/null 2>&1; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - the compositions did not make both ConfigMaps within $((TIMEOUT * 2))s" >&2
    describe with
    describe without
    exit 1
  fi
  sleep 3
done
echo "ok   - both compositions ran: each made its ConfigMap"

kubectl -n "$NS" wait autoreadysmokes.smoke.stakater.com/with --for=condition=Ready --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
  echo "FAIL - with function-auto-ready in the pipeline, the composite resource did not become Ready within $((TIMEOUT * 2))s" >&2
  describe with
  exit 1
}
echo "ok   - with function-auto-ready in the pipeline, the composite resource became Ready"

# The control has had at least as long. It must still not be Ready.
ready=$(kubectl -n "$NS" get autoreadysmokes.smoke.stakater.com without \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
if [ "$ready" = "True" ]; then
  echo "FAIL - control: without function-auto-ready the composite resource became Ready too, so the test proves nothing" >&2
  exit 1
fi
echo "ok   - control: without it, the same composite resource is not Ready (Ready=${ready:-unset})"
