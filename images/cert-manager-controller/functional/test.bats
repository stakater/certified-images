#!/usr/bin/env bats
# Functional test for the cert-manager controller (ADR-010), in bats (story
# T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has cert-manager up with this image as
# its controller. stacks/cert-manager runs it against our three images.
#
# Proves the controller does its job, issuing, the way SCO's issuers chain:
#   - a self-signed ClusterIssuer issues a CA certificate;
#   - an Issuer on that CA issues a certificate: its Secret holds a key, a
#     certificate and, as its chain, that CA's certificate, and the request
#     the controller made for it was approved and signed by that Issuer.
# Control: the certificate's Secret does not exist before it is asked for.
# (No OpenSSL check: UBI minimal, the client image tests use, has no openssl.)
#
# Re-runnable in the same namespace (the smoke test runs it twice, then on a
# do-nothing stand-in): every name carries the run's number, and teardown_file
# removes what the run made, the ClusterIssuer too.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN ROOT_ISSUER="fn-selfsigned-$RUN" CA="fn-ca-$RUN" LEAF="fn-leaf-$RUN"
}

teardown_file() {
  kubectl -n "$NS" delete certificates.cert-manager.io "$CA" "$LEAF" --ignore-not-found >/dev/null 2>&1
  kubectl -n "$NS" delete issuers.cert-manager.io "$CA" --ignore-not-found >/dev/null 2>&1
  kubectl -n "$NS" delete secret "$CA" "$LEAF" --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterissuers.cert-manager.io "$ROOT_ISSUER" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

ready() { # <namespace> <kind/name>: wait until Ready; on failure say why
  if ! kubectl -n "$1" wait "$2" --for=condition=Ready --timeout="${TIMEOUT}s" >/dev/null 2>&1; then
    kubectl -n "$1" get "$2" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' >&2 || true
    return 1
  fi
}

@test "control: the certificate's Secret does not exist yet" {
  run kubectl -n "$NS" get secret "$LEAF"
  assert_failure
}

@test "a self-signed ClusterIssuer issues a CA certificate" {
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
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: $ROOT_ISSUER
YAML
  run ready "$NS" "certificate.cert-manager.io/$CA"
  assert_success
}

@test "an Issuer on that CA issues a certificate, and its Secret holds a certificate signed by that CA" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: $CA
spec:
  ca:
    secretName: $CA
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $LEAF
spec:
  secretName: $LEAF
  dnsNames: [leaf.functional.test]
  issuerRef:
    group: cert-manager.io
    kind: Issuer
    name: $CA
YAML
  run ready "$NS" "certificate.cert-manager.io/$LEAF"
  assert_success

  # The Secret holds a key and a certificate of its own, and as its chain the
  # CA's certificate: what the CA Issuer puts there when it signs.
  ca=$(kubectl -n "$NS" get secret "$CA" -o jsonpath='{.data.tls\.crt}')
  [ -n "$ca" ]
  run jq -e --arg ca "$ca" '(.data["tls.key"] | length) > 0 and (.data["tls.crt"] | length) > 0
    and .data["tls.crt"] != $ca and .data["ca.crt"] == $ca' <<<"$(kubectl -n "$NS" get secret "$LEAF" -o json)"
  assert_success
  # The request the controller made for it was approved, and signed by that Issuer.
  # cert-manager names the Certificate in an annotation of its requests, not a
  # label (requestmanager_controller.go at v1.21.3).
  requests=$(kubectl -n "$NS" get certificaterequests.cert-manager.io -o json)
  run jq -e --arg ca "$CA" --arg leaf "$LEAF" '[.items[]
    | select(.metadata.annotations["cert-manager.io/certificate-name"] == $leaf)
    | select(.spec.issuerRef.name == $ca)
    | select(any(.status.conditions[]?; .type == "Approved" and .status == "True"))
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length == 1' <<<"$requests"
  assert_success
}
