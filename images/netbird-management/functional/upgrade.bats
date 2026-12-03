#!/usr/bin/env bats
# Upgrade test for the NetBird management server (story T.2 step 2, ADR-010):
# the previous published release (TEST_PREVIOUS_IMAGE) runs with its SQLite
# store and the embedded identity provider's state on a persistent volume; it
# is set up with a first user, that user logs in, and a group is created
# through the API. The pod is then started again from this build (TEST_IMAGE)
# on the same volume and configuration (same encryption key). This build must
# log the same user in, read the group back and rename it.
# Run by scripts/smoke-test.sh after the functional test, with the pod of
# smoke/deploy.sh under its own name. Re-runnable: every name carries this
# run's number.
# Control: the group does not exist before the previous release creates it.
#
# The login is the dashboard's: an authorization-code login through the
# embedded identity provider's own login form (it allows no password grant).
# A form post cannot be made through kubectl's proxy, so the login and the
# authenticated API calls are made from a small client pod.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PREVIOUS=${TEST_PREVIOUS_IMAGE:?TEST_PREVIOUS_IMAGE must be set}
  export NEW=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN="$(date +%s)$RANDOM"
  export NAME="nb-up-$RUN"
  export CLIENT="$NAME-client"
  export PROXY="/api/v1/namespaces/$NS/pods/$NAME:8080/proxy"
  export EMAIL="owner-$RUN@upgrade.invalid"
  export PASSWORD="Upgrade-test-only-$RUN!"
  export GROUP="upgrade-$RUN"
  export DEPLOY="$BATS_TEST_DIRNAME/../smoke/deploy.sh"
  # As in smoke/deploy.sh (DashboardRedirectURIs).
  export REDIRECT=http://127.0.0.1/nb-auth
}

teardown_file() {
  kubectl -n "$NS" delete pod "$NAME" "$CLIENT" --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$NAME-data" secret "$NAME-config" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# deploy <image>: the management pod of smoke/deploy.sh, under this run's name.
# Its own "ok" lines are kept out of bats's output, and shown if it fails.
deploy() {
  if ! NETBIRD_SMOKE_NAME="$NAME" TEST_IMAGE="$1" "$DEPLOY" >"$BATS_FILE_TMPDIR/deploy.log" 2>&1; then
    sed 's/^/# /' "$BATS_FILE_TMPDIR/deploy.log"
    return 1
  fi
}
image() { kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.spec.containers[0].image}'; }
base() { printf 'http://%s:8080' "$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.podIP}')"; }
cx() { kubectl -n "$NS" exec "$CLIENT" -- "$@"; }
location() { cx curl -s -m 60 -D - -o /dev/null "$@" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p'; }
# login: the access token the identity provider issues to the first user, or
# nothing.
login() {
  local b u c code
  b=$(base) || return 1
  u=$(location "$b/oauth2/auth/local?client_id=netbird-dashboard&redirect_uri=$(jq -rn --arg r "$REDIRECT" '$r | @uri')&response_type=code&scope=openid+email+profile&state=upgrade")
  [ -n "$u" ] || return 1
  c=$(location --data-urlencode "login=$EMAIL" --data-urlencode "password=$PASSWORD" "$b$u")
  case "$c" in *code=*) ;; *) return 1 ;; esac
  code=${c#*code=}
  code=${code%%&*}
  cx curl -s -m 60 "$b/oauth2/token" -d grant_type=authorization_code -d "code=$code" \
    -d client_id=netbird-dashboard --data-urlencode "redirect_uri=$REDIRECT" | jq -r '.access_token // ""'
}
keep_token() {
  local t
  t=$(login) || true
  [ -n "$t" ] || return 1
  printf '%s' "$t" >"$BATS_FILE_TMPDIR/token"
}
api() { # api <method> <path under /api> [JSON body]
  local b
  b=$(base) || return 1
  cx curl -s -f -m 60 -X "$1" -H "Authorization: Bearer $(cat "$BATS_FILE_TMPDIR/token")" \
    -H 'Content-Type: application/json' ${3:+-d "$3"} "$b/api/$2"
}
group_id() { # group_id <name>: the ID of the group of that name, or nothing
  local g
  g=$(api GET groups) || return 1
  jq -r --arg n "$1" '.[] | select(.name == $n) | .id' <<<"$g"
}

@test "the previous release runs the management server with its data on a persistent volume" {
  run deploy "$PREVIOUS"
  assert_success
  run image
  assert_output "$PREVIOUS"
}

@test "the previous release is set up with a first user, who logs in" {
  printf '{"email":"%s","password":"%s","name":"Upgrade Owner"}' "$EMAIL" "$PASSWORD" >"$BATS_FILE_TMPDIR/setup.json"
  run kubectl create --raw "$PROXY/api/setup" -f "$BATS_FILE_TMPDIR/setup.json"
  assert_success
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}" || fail "could not start the client pod the login is made from"
  keep_token || fail "the first user could not log in to the previous release"
}

@test "control: the group does not exist before the previous release creates it" {
  run group_id "$GROUP"
  assert_success
  assert_output ""
}

@test "the previous release creates a group" {
  run api POST groups "{\"name\":\"$GROUP\"}"
  assert_success
  id=$(jq -r '.id // ""' <<<"$output")
  [ -n "$id" ] || fail "creating the group returned no id: $output"
  printf '%s' "$id" >"$BATS_FILE_TMPDIR/group"
  run group_id "$GROUP"
  assert_output "$id"
}

@test "started again from this build on the same volume, the management server is up" {
  run kubectl -n "$NS" delete pod "$NAME" --wait=true --timeout=120s
  assert_success
  run deploy "$NEW"
  assert_success
  run image
  assert_output "$NEW"
}

@test "this build logs the same user in and reads back the group the previous release created" {
  keep_token || fail "the first user could not log in to this build"
  run group_id "$GROUP"
  assert_success
  assert_output "$(cat "$BATS_FILE_TMPDIR/group")"
}

@test "this build renames the group" {
  id=$(cat "$BATS_FILE_TMPDIR/group")
  run api PUT "groups/$id" "{\"name\":\"$GROUP-renamed\"}"
  assert_success
  run group_id "$GROUP-renamed"
  assert_output "$id"
}
