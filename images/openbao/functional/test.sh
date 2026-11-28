#!/usr/bin/env bash
# Functional test for OpenBao (docs/planning/f1-functional-tests.md).
# Run by scripts/smoke-test.sh once the pod is up, in the same namespace.
#
# Proves OpenBao does its job as a secrets store:
#   - a secret that is written can be read back, with the same value;
#   - a request with a wrong token is refused, so it is not open to anyone.
# Control: the secret does not exist before it is written.
#
# It talks to the server with the image's own bao command, inside the pod.
# The root token is the fixed one the smoke test starts the server with; it
# exists only in this throwaway pod.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:-smoke}
VALUE=smoke-value-$$

bao() { # bao <token> <arguments...>: run the image's bao against the server in the pod
  local token=$1
  shift
  kubectl -n "$NS" exec "$POD" -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$token" /usr/bin/bao "$@"
}

if bao smoke-root kv get -field=answer secret/smoke >/dev/null 2>&1; then
  echo "FAIL - the secret exists before it is written" >&2
  exit 1
fi
bao smoke-root secrets list >/dev/null || {
  echo "FAIL - OpenBao does not answer an authenticated request" >&2
  exit 1
}
echo "ok   - control: OpenBao answers, and the secret does not exist yet"

bao smoke-root kv put secret/smoke answer="$VALUE" >/dev/null || {
  echo "FAIL - OpenBao refused to store a secret" >&2
  exit 1
}
got=$(bao smoke-root kv get -field=answer secret/smoke)
if [ "$got" != "$VALUE" ]; then
  echo "FAIL - read back '$got', expected '$VALUE'" >&2
  exit 1
fi
echo "ok   - a secret written to OpenBao is read back with the same value"

if bao not-the-token kv get -field=answer secret/smoke >/dev/null 2>&1; then
  echo "FAIL - OpenBao returned the secret to a request with a wrong token" >&2
  exit 1
fi
echo "ok   - a request with a wrong token is refused"
