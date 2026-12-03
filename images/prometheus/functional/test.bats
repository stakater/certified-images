#!/usr/bin/env bats
# Functional test for Prometheus (ADR-010), in bats (story T.2, SA-9844).
# Same scenarios as the bash version. Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once smoke/deploy.sh has it up as
# pod "prometheus".
#
# Proves Prometheus does its job:
#   - it scrapes a target (itself, per the configuration in the image), stores
#     the result and answers a query for it;
#   - it serves its web UI, which shows the UI built in this image's build was
#     put into the binary.
#   - what it stored survives a clean restart, and survives being killed (its
#     write-ahead log is replayed).
# Control: a query for a job that does not exist returns nothing, so a result
# for the real job is not just "every query returns something".
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PROXY="/api/v1/namespaces/$NS/pods/prometheus:9090/proxy"
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

UP='up%7Bjob%3D%22prometheus%22%7D'
# query <PromQL, URL-encoded>: the value of the first result, or nothing.
query() { kubectl get --raw "$PROXY/api/v1/query?query=$1" | jq -r '.data.result[0].value[1] // ""'; }
up_is_1() { [ "$(query "$UP")" = 1 ]; }
value_at() { # <unix time>: up{job="prometheus"} as stored at that moment, or nothing
  kubectl get --raw "$PROXY/api/v1/query?query=$UP&time=$1" 2>/dev/null |
    jq -r '.data.result[0].value[1] // ""'
}
# marked: a moment (unix time, whole seconds) at which a sample taken in the
# 20 seconds before it is stored. A sample scraped in the current second is
# newer than that second's start, so asking once can miss it (seen in CI,
# 2026-11-30); ask until one is there.
marked() {
  local deadline t count
  deadline=$(($(date +%s) + TIMEOUT))
  while :; do
    t=$(date +%s)
    count=$(kubectl get --raw "$PROXY/api/v1/query?query=count_over_time($UP%5B20s%5D)&time=$t" 2>/dev/null |
      jq -r '.data.result[0].value[1] // "0"')
    if [ "$count" != "0" ] && [ "$(value_at "$t")" = "1" ]; then
      printf '%s' "$t"
      return 0
    fi
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 3
  done
}
# restart <extra arguments for kubectl delete>: remove the pod and make it
# again from its own definition; its data directory is a volume that outlives
# it (smoke/deploy.sh).
restart() {
  restart_pod "$NS" prometheus $((TIMEOUT * 2)) "$1" || {
    kubectl -n "$NS" logs prometheus --tail=15 >&2 || true
    return 1
  }
}

@test "control: a query for a job that does not exist returns nothing" {
  run kubectl get --raw "$PROXY/api/v1/query?query=vector(1)"
  assert_success
  run query 'up%7Bjob%3D%22no-such-job%22%7D'
  assert_success
  assert_output ""
}

@test "it scraped its target, stored the sample and answers the query: up{job=\"prometheus\"} is 1" {
  eventually "$TIMEOUT" up_is_1 ||
    fail "up{job=\"prometheus\"} was not 1 within ${TIMEOUT}s: the scrape did not succeed or was not stored"
  run query "$UP"
  assert_output 1
}

@test "the web UI built into the binary is served, page and script" {
  run kubectl get --raw "$PROXY/query"
  assert_success
  assert_output --partial '<div id="root"'
  asset=$(printf '%s' "$output" | grep -o '/assets/[^"]*\.js' | sed -n '1p')
  [ -n "$asset" ] || fail "the UI page names no script"
  run kubectl get --raw "$PROXY$asset"
  assert_success
}

# Persistence (ADR-010 layer 3; copied from Hummingbird's "persistence" test
# for Prometheus): what it stored survives a restart, and survives being
# killed. The moments marked are kept in BATS_FILE_TMPDIR for the next case.
@test "what it stored before a clean stop is still there after it starts again" {
  run marked
  assert_success
  before=$output
  printf '%s' "$before" >"$BATS_FILE_TMPDIR/before"
  restart "" || fail "Prometheus did not come back after being stopped"
  run value_at "$before"
  assert_output 1
}

@test "what it stored survives being killed: it replays its write-ahead log" {
  before=$(cat "$BATS_FILE_TMPDIR/before")
  # Wait for a sample taken since the restart first: after 21 seconds, a
  # sample from the last 20 was taken since the restart.
  sleep 21
  run marked
  assert_success
  again=$output
  restart "--grace-period=0 --force" || fail "Prometheus did not come back after being killed"
  run value_at "$again"
  assert_output 1
  run value_at "$before"
  assert_output 1
}
