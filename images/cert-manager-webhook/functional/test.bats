#!/usr/bin/env bats
# Functional test for the cert-manager webhook (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has cert-manager up with this image as
# its webhook (and upstream's controller and CA injector). stacks/cert-manager
# runs it against our three images.
#
# Proves the webhook does its job, admission:
#   - control: a valid Certificate is accepted;
#   - a Certificate the CRD's schema allows but cert-manager does not (a
#     duration under the one-hour minimum) is refused, and the refusal comes
#     from cert-manager's webhook, with its own message: the API server names
#     the webhook that denied it, which schema validation alone never does.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# teardown_file removes what the run made.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN VALID="fn-valid-$RUN" INVALID="fn-invalid-$RUN"
}

teardown_file() {
  kubectl -n "$NS" delete certificates.cert-manager.io "$VALID" "$INVALID" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

certificate() { # <name> <duration>
  kubectl -n "$NS" create -f - 2>&1 <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $1
spec:
  secretName: $1
  duration: $2
  dnsNames: [webhook.functional.test]
  issuerRef:
    group: cert-manager.io
    kind: Issuer
    name: functional-test-none
YAML
}

@test "control: a valid Certificate is accepted" {
  run certificate "$VALID" 2160h
  assert_success
}

@test "an invalid Certificate is refused by cert-manager's webhook, with its message" {
  run certificate "$INVALID" 1m
  assert_failure
  assert_output --partial 'admission webhook "webhook.cert-manager.io" denied the request'
  assert_output --partial "certificate duration must be greater than 1h0m0s"
  run kubectl -n "$NS" get certificates.cert-manager.io "$INVALID"
  assert_failure
}
