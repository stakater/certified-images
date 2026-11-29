#!/usr/bin/env bash
# Functional test for the NetBird management server
# (docs/planning/f1-functional-tests.md). Run by scripts/smoke-test.sh once
# smoke/deploy.sh has it up as pod "management".
#
# Proves the server does the first thing a control plane must do, and that the
# part of it built with cgo (the embedded SQLite) works on UBI:
#   - a new instance says it needs setting up;
#   - the API refuses a request without a login;
#   - creating the first user succeeds, and the instance then says it no
#     longer needs setting up: the user was written to the database and read
#     back;
#   - the embedded identity provider serves its discovery document under the
#     configured issuer.
# Not covered: peers. That needs a client, a signal and a relay server
# together (a stack test, not built yet).
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
PROXY="/api/v1/namespaces/$NS/pods/management:8080/proxy"
ISSUER=http://127.0.0.1:8080/oauth2 # as in smoke/deploy.sh

setup_required() { kubectl get --raw "$PROXY/api/instance" | jq -r '.setup_required'; }

before=$(setup_required) || {
  echo "FAIL - the management server does not answer /api/instance" >&2
  exit 1
}
if [ "$before" != "true" ]; then
  echo "FAIL - a new instance reports setup_required=$before, expected true" >&2
  exit 1
fi
echo "ok   - a new instance says it needs setting up"

# Control: without a login the API must refuse, so the success below is not
# just "every request succeeds".
if kubectl get --raw "$PROXY/api/users" >/dev/null 2>&1; then
  echo "FAIL - /api/users answered without a login" >&2
  exit 1
fi
echo "ok   - control: /api/users refuses a request without a login"

created=$(printf '%s' '{"email":"owner@smoke.invalid","password":"Smoke-test-only-1!","name":"Smoke Owner"}' |
  kubectl create --raw "$PROXY/api/setup" -f -) || {
  echo "FAIL - creating the first user was refused" >&2
  exit 1
}
user=$(printf '%s' "$created" | jq -r '.user_id // ""')
if [ -z "$user" ]; then
  echo "FAIL - creating the first user returned no user_id" >&2
  exit 1
fi
after=$(setup_required)
if [ "$after" != "false" ]; then
  echo "FAIL - after creating the first user the instance reports setup_required=$after, expected false" >&2
  exit 1
fi
echo "ok   - the first user is created and stored: the instance no longer needs setting up"

issuer=$(kubectl get --raw "$PROXY/oauth2/.well-known/openid-configuration" | jq -r '.issuer // ""')
if [ "$issuer" != "$ISSUER" ]; then
  echo "FAIL - the identity provider names issuer '$issuer', expected '$ISSUER'" >&2
  exit 1
fi
echo "ok   - the embedded identity provider serves discovery for $ISSUER"

# Persistence (ADR-010 layer 3; copied from Hummingbird's "persistence"
# tests): what it stored survives a restart, and survives being killed. The
# data directory is a volume that outlives the pod (smoke/deploy.sh).
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"
TIMEOUT=${TEST_TIMEOUT:-90}
restart_pod "$NS" management "$((TIMEOUT * 2))" || {
  echo "FAIL - persistence: the management server did not come back after being stopped" >&2
  kubectl -n "$NS" logs management --tail=15 >&2 || true
  exit 1
}
if [ "$(setup_required)" != "false" ]; then
  echo "FAIL - persistence: after a clean restart the instance asks to be set up again; the first user is gone" >&2
  exit 1
fi
echo "ok   - the first user is still there after a clean restart"
restart_pod "$NS" management "$((TIMEOUT * 2))" "--grace-period=0 --force" || {
  echo "FAIL - persistence: the management server did not come back after being killed" >&2
  kubectl -n "$NS" logs management --tail=15 >&2 || true
  exit 1
}
if [ "$(setup_required)" != "false" ]; then
  echo "FAIL - persistence: after being killed the instance asks to be set up again; the first user is gone" >&2
  exit 1
fi
echo "ok   - and after being killed"
