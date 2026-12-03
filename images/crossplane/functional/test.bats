#!/usr/bin/env bats
# Functional test for Crossplane (ADR-010), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has Crossplane up.
#
# Proves Crossplane does its job, end to end:
#   - its package manager installs a provider (pulls the package, installs its
#     CRDs, starts its controller);
#   - a resource of that provider is reconciled and becomes Ready.
# Control: the provider's resource type does not exist before the install, so
# a pass cannot come from something left behind. The type is cluster-scoped
# and its name is fixed, so the test removes the provider it installed, and
# waits until the type is gone, before it ends: a second run (and the
# mutation check, PR #164) starts from a cluster without it.
#
# The provider is provider-nop, upstream's test provider, pinned by digest. It
# needs the network to pull. Its pod runs under the same restricted settings,
# supplied through a DeploymentRuntimeConfig: Crossplane's default for provider
# pods does not satisfy restricted pod security or OpenShift's restricted SCC.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PACKAGE=xpkg.crossplane.io/crossplane-contrib/provider-nop:v0.6.0@sha256:714fb0496f607c6b38c0bafad7e49dddd5c604c08f5883d61985f89b4b0923c2
  export CRD=nopresources.nop.crossplane.io
  # Unique per run, for what the test makes in the namespace.
  NOP=smoke-$(date +%s)$RANDOM
  export NOP
}

# Crossplane must still run here: the resource's finalizer belongs to the
# provider, and the provider's to Crossplane. Removing the provider removes
# its CRDs (they are owned by its revision).
teardown_file() {
  kubectl -n "$NS" delete nopresource.nop.crossplane.io "$NOP" --ignore-not-found --timeout="${TIMEOUT}s" >/dev/null 2>&1 || true
  kubectl delete provider.pkg.crossplane.io smoke-provider-nop --ignore-not-found --timeout="$((TIMEOUT * 2))s" >/dev/null || return 1
  kubectl wait --for=delete "crd/$CRD" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "the provider's CRD $CRD is still there after the provider was removed" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

apply_nop() {
  kubectl -n "$NS" apply -f - 2>&1 <<YAML
apiVersion: nop.crossplane.io/v1alpha1
kind: NopResource
metadata:
  name: $NOP
spec:
  forProvider:
    conditionAfter:
      - time: 1s
        conditionType: Ready
        conditionStatus: "True"
YAML
}

@test "control: the provider's resource type does not exist yet" {
  run kubectl get crd "$CRD"
  assert_failure
}

@test "Crossplane installed a provider: package pulled, CRDs installed, controller running" {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata:
  name: smoke-restricted
spec:
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          securityContext:
            runAsNonRoot: true
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: package-runtime
              securityContext:
                runAsNonRoot: true
                allowPrivilegeEscalation: false
                capabilities:
                  drop: ["ALL"]
                seccompProfile:
                  type: RuntimeDefault
---
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: smoke-provider-nop
spec:
  package: $PACKAGE
  runtimeConfigRef:
    name: smoke-restricted
YAML
  run kubectl wait provider.pkg.crossplane.io/smoke-provider-nop --for=condition=Healthy --timeout="$((TIMEOUT * 2))s"
  if [ "$status" -ne 0 ]; then
    kubectl get provider.pkg.crossplane.io smoke-provider-nop -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' >&2 || true
  fi
  assert_success
}

@test "a resource of that provider was reconciled and is Ready" {
  # A Healthy provider is not yet a listening one: its admission webhook starts
  # a moment after its controller, and until then the API server refuses the
  # resource ("connection refused"). Retry until the webhook answers.
  if ! eventually "$TIMEOUT" apply_nop >/dev/null; then
    run apply_nop
    assert_success
  fi
  run kubectl -n "$NS" wait "nopresource.nop.crossplane.io/$NOP" --for=condition=Ready --timeout="${TIMEOUT}s"
  if [ "$status" -ne 0 ]; then
    kubectl -n "$NS" get "nopresource.nop.crossplane.io/$NOP" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}' >&2 || true
  fi
  assert_success
}
