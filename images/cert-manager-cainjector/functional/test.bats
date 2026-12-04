#!/usr/bin/env bats
# Functional test for the cert-manager CA injector (ADR-010), in bats (story
# T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has cert-manager up with this image as
# its CA injector (and upstream's controller and webhook). stacks/cert-manager
# runs it against our three images.
#
# Proves the CA injector does its job: a ValidatingWebhookConfiguration
# annotated cert-manager.io/inject-ca-from=<namespace>/<certificate> gets that
# certificate's CA as its caBundle, byte for byte the ca.crt of the
# certificate's Secret.
# Control: the caBundle is empty while the certificate does not exist, so a
# pass cannot come from anything but the injection.
#
# The webhook configuration matches nothing real (an API group that does not
# exist) and points at no service, so it changes nothing in the cluster.
# Re-runnable in the same namespace: every name carries the run's number, and
# teardown_file removes what the run made, the cluster-scoped objects too.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN ROOT_ISSUER="fn-selfsigned-$RUN" CA="fn-ca-$RUN" VWC="fn-inject-$RUN"
}

teardown_file() {
  kubectl delete validatingwebhookconfiguration "$VWC" --ignore-not-found >/dev/null 2>&1
  kubectl -n "$NS" delete certificates.cert-manager.io "$CA" --ignore-not-found >/dev/null 2>&1
  kubectl -n "$NS" delete secret "$CA" --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterissuers.cert-manager.io "$ROOT_ISSUER" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

ca_bundle() {
  kubectl get validatingwebhookconfiguration "$VWC" -o jsonpath='{.webhooks[0].clientConfig.caBundle}'
}

# injected <expected base64>: the caBundle is exactly that
injected() {
  [ "$(ca_bundle)" = "$1" ]
}

@test "control: an annotated webhook configuration has no CA while its certificate does not exist" {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata:
  name: $VWC
  annotations:
    cert-manager.io/inject-ca-from: $NS/$CA
webhooks:
  - name: inject.functional.test
    admissionReviewVersions: [v1]
    sideEffects: None
    failurePolicy: Ignore
    clientConfig:
      service:
        namespace: $NS
        name: $VWC
    rules:
      - apiGroups: [functional.test]
        apiVersions: [v1]
        operations: [CREATE]
        resources: [nothings]
YAML
  sleep 5
  run ca_bundle
  assert_success
  assert_output ""
}

@test "once the certificate is issued, the CA injector puts its CA into the webhook configuration" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: $ROOT_ISSUER
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $CA
spec:
  isCA: true
  commonName: functional-test-ca
  secretName: $CA
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: $ROOT_ISSUER
YAML
  run kubectl -n "$NS" wait "certificate.cert-manager.io/$CA" --for=condition=Ready --timeout="${TIMEOUT}s"
  assert_success
  want=$(kubectl -n "$NS" get secret "$CA" -o jsonpath='{.data.ca\.crt}')
  [ -n "$want" ]
  run eventually "$TIMEOUT" injected "$want"
  if [ "$status" -ne 0 ]; then
    echo "caBundle is '$(ca_bundle | cut -c1-60)...', expected the ca.crt of Secret $CA" >&2
  fi
  assert_success
}
