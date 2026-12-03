#!/usr/bin/env bats
# Functional test for OpenBao (ADR-010, docs/planning/f1-functional-tests.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the pod is up, in the same namespace.
#
# Proves OpenBao does its job as a secrets store:
#   - a secret that is written can be read back, with the same value;
#   - a request with a wrong token is refused, so it is not open to anyone.
# Control: the secret does not exist before it is written.
#
# It talks to the server with the image's own bao command, inside the pod.
# The root token is the fixed one the smoke test starts the server with; it
# exists only in this throwaway pod.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export VALUE=smoke-value-$$
}

setup() {
  # kubectl exec says which container it picked on stderr; compare stdout only.
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

bao() { # bao <token> <arguments...>: run the image's bao against the server in the pod
  local token=$1
  shift
  kubectl -n "$NS" exec "$POD" -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$token" /usr/bin/bao "$@"
}

@test "control: OpenBao answers, and the secret does not exist yet" {
  run bao smoke-root kv get -field=answer secret/smoke
  assert_failure
  run bao smoke-root secrets list
  assert_success
}

@test "a secret written to OpenBao is read back with the same value" {
  run bao smoke-root kv put secret/smoke answer="$VALUE"
  assert_success
  run --separate-stderr bao smoke-root kv get -field=answer secret/smoke
  assert_success
  assert_output "$VALUE"
}

@test "a request with a wrong token is refused" {
  run --separate-stderr bao not-the-token kv get -field=answer secret/smoke
  assert_failure
  refute_output --partial "$VALUE"
}
