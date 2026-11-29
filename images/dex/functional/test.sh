#!/usr/bin/env bash
# Functional test for Dex (docs/planning/f1-functional-tests.md).
# Run by scripts/smoke-test.sh once Dex is up, in the same namespace.
#
# Proves Dex does what an OpenID Connect provider must do first:
#   - it serves a discovery document whose issuer is the configured one;
#   - it serves at least one signing key at the address that document names;
#   - it does NOT serve a discovery document under a different issuer path;
#   - it logs a known user in and issues a signed ID token, and refuses a
#     wrong password.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:-smoke}
TIMEOUT=${TEST_TIMEOUT:-90}
ISSUER=http://127.0.0.1:5556/dex # as in image.yaml's smoke config

get() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$POD:5556/proxy$1"; }

discovery=$(get /dex/.well-known/openid-configuration) || {
  echo "FAIL - no OpenID Connect discovery document at /dex/.well-known/openid-configuration" >&2
  exit 1
}
issuer=$(printf '%s' "$discovery" | jq -r '.issuer // ""')
if [ "$issuer" != "$ISSUER" ]; then
  echo "FAIL - discovery document names issuer '$issuer', expected '$ISSUER'" >&2
  exit 1
fi
for field in authorization_endpoint token_endpoint jwks_uri; do
  [ -n "$(printf '%s' "$discovery" | jq -r --arg f "$field" '.[$f] // ""')" ] || {
    echo "FAIL - discovery document has no $field" >&2
    exit 1
  }
done
echo "ok   - serves OpenID Connect discovery for $ISSUER"

# Signing keys are generated at start-up; allow them a moment.
deadline=$(($(date +%s) + TIMEOUT))
while :; do
  keys=$(get /dex/keys 2>/dev/null | jq -r '(.keys // []) | length' 2>/dev/null || echo 0)
  [ "${keys:-0}" -ge 1 ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - no signing key at /dex/keys within ${TIMEOUT}s" >&2
    exit 1
  fi
  sleep 2
done
echo "ok   - serves $keys signing key(s)"

# Control: discovery must not answer under some other issuer path.
if get /other/.well-known/openid-configuration >/dev/null 2>&1; then
  echo "FAIL - a discovery document is served under /other, which is not the issuer path" >&2
  exit 1
fi
echo "ok   - no discovery document outside the issuer path"

# It does what an identity provider is for: log a user in and issue a signed
# token (ADR-010 layer 3: more than one scenario). The user and the client are
# in the smoke configuration (image.yaml). A form post cannot be made through
# kubectl's proxy, so it is made from a small client pod.
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"
client_pod "$NS" dex-client "${TEST_RUN_AS_USER:-}" || {
  echo "FAIL - could not start the client pod the login is made from" >&2
  exit 1
}
ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
login() { # <password>: the token endpoint's answer to a password login
  kubectl -n "$NS" exec dex-client -- curl -s -m 10 -u functional-client:functional-client-secret \
    -d grant_type=password -d scope=openid -d username=user@smoke.invalid --data-urlencode "password=$1" \
    "http://$ip:5556/dex/token"
}
refused=$(login wrong-password) || true
if printf '%s' "$refused" | jq -e '.id_token' >/dev/null 2>&1; then
  echo "FAIL - control: Dex issued a token for a wrong password" >&2
  exit 1
fi
echo "ok   - control: a wrong password gets no token"

answer=$(login password) || true
token=$(printf '%s' "$answer" | jq -r '.id_token // ""' 2>/dev/null || true)
if ! [[ "$token" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]]; then
  echo "FAIL - Dex did not issue an ID token for the right password. It answered: $(printf '%s' "$answer" | cut -c1-200)" >&2
  exit 1
fi
# The token's middle part says who issued it and for whom.
claims=$(printf '%s' "$token" | cut -d. -f2 | tr '_-' '/+')
case $((${#claims} % 4)) in 2) claims="$claims==" ;; 3) claims="$claims=" ;; esac
claims=$(printf '%s' "$claims" | base64 -d 2>/dev/null || printf '%s' "$claims" | base64 -D 2>/dev/null || true)
iss=$(printf '%s' "$claims" | jq -r '.iss // ""' 2>/dev/null || true)
email=$(printf '%s' "$claims" | jq -r '.email // ""' 2>/dev/null || true)
if [ "$iss" != "$ISSUER" ]; then
  echo "FAIL - the token names issuer '$iss', expected '$ISSUER'" >&2
  exit 1
fi
echo "ok   - it logged the user in and issued a signed ID token from $ISSUER${email:+ for $email}"
kubectl -n "$NS" delete pod dex-client --wait=false >/dev/null 2>&1 || true
