#!/usr/bin/env bash
# Functional test for function-kcl (docs/planning/f1-functional-tests.md,
# story K.1). Run by scripts/smoke-test.sh once scripts/xpkg-smoke.sh has
# Crossplane install the package.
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
# ConfigMaps). They are named after this test and removed at the end.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
# kcl-lang.io/lib v0.13.2, go/lib/linux-amd64/libkcl.so, as upstream ships it
# (from the Go module proxy, 2026-12-02).
UPSTREAM_ENGINE=a706336b3bc79fd3756371c48c11e39c681390c63791cf63f3c987b519e53abf

cleanup() {
  kubectl -n "$NS" delete kclsmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io kcl-smoke --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io kclsmokes.smoke.stakater.com --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete clusterrole kcl-smoke-configmaps --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

if kubectl -n "$NS" get configmap made-by-kcl >/dev/null 2>&1; then
  echo "FAIL - control: the ConfigMap exists before the function was asked for it" >&2
  exit 1
fi
echo "ok   - control: the ConfigMap does not exist yet"

pod=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-kcl -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -z "$pod" ]; then
  echo "FAIL - no function-kcl pod in namespace $NS" >&2
  exit 1
fi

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
                    name: "made-by-kcl"
                    annotations: {
                        "krm.kcl.dev/composition-resource-name": "configmap"
                    }
                }
                data: {
                    greeting: oxr.spec.greeting.upper() + "-" + str(6 * 7)
                }
            }]
YAML

kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/kclsmokes.smoke.stakater.com \
  --for=condition=Established --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
  echo "FAIL - Crossplane did not establish the test's composite resource definition within ${TIMEOUT}s" >&2
  exit 1
}

# The new API may take a moment to be served.
deadline=$(($(date +%s) + TIMEOUT))
until kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<'YAML'; do
apiVersion: smoke.stakater.com/v1alpha1
kind: KclSmoke
metadata:
  name: functional
spec:
  greeting: hello
YAML
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - could not create the test's composite resource within ${TIMEOUT}s" >&2
    exit 1
  fi
  sleep 2
done

deadline=$(($(date +%s) + TIMEOUT * 2))
value=""
while :; do
  value=$(kubectl -n "$NS" get configmap made-by-kcl -o jsonpath='{.data.greeting}' 2>/dev/null || true)
  [ -n "$value" ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - the composition did not produce the ConfigMap within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" get kclsmokes.smoke.stakater.com functional -o json |
      jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 8 >&2 || true
    kubectl -n "$NS" logs "$pod" --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
if [ "$value" != "HELLO-42" ]; then
  echo "FAIL - the KCL program should have produced 'HELLO-42', the ConfigMap has '$value'" >&2
  exit 1
fi
echo "ok   - the function ran the KCL program: the composition produced the ConfigMap with the computed value"

recorded=$(kubectl -n "$NS" exec "$pod" -- cat /licenses/libkcl.so.sha256 2>/dev/null | tr -d '[:space:]' || true)
loaded=$(kubectl -n "$NS" exec "$pod" -- sha256sum /tmp/libkcl.so 2>/dev/null | cut -d' ' -f1 || true)
if ! [[ "$recorded" =~ ^[a-f0-9]{64}$ ]] || ! [[ "$loaded" =~ ^[a-f0-9]{64}$ ]]; then
  echo "FAIL - could not read the engine's checksums (recorded '$recorded', loaded '$loaded')" >&2
  exit 1
fi
if [ "$loaded" != "$recorded" ]; then
  echo "FAIL - the engine the function loaded ($loaded) is not the one built with this image ($recorded)" >&2
  exit 1
fi
if [ "$loaded" = "$UPSTREAM_ENGINE" ]; then
  echo "FAIL - the engine the function loaded is upstream's prebuilt one" >&2
  exit 1
fi
echo "ok   - the engine it loaded is the one built here ($loaded), not upstream's prebuilt one"
