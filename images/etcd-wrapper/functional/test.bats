#!/usr/bin/env bats
# Functional test for etcd-wrapper (ADR-010, docs/planning/f1-functional-tests.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the etcd pod up, with this image as the etcd
# container.
#
# Proves the etcd it starts does what etcd is for: a key that is written can be
# read back with the same value.
# Control: the key does not exist before it is written, so a pass cannot come
# from something left behind. The key is unique to this run, so the test can
# run again on the same etcd (scripts/smoke-test.sh does, T.2, SA-9845).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PROXY="/api/v1/namespaces/$NS/pods/etcd-smoke-0"
  KEY=smoke-key-$(date +%s)$RANDOM
  export KEY
  export VALUE=smoke-value-$$
}

teardown_file() {
  etcd deleterange "{\"key\":\"$(b64 "$KEY")\"}" >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
etcd() { # etcd <put|range> <json body>: etcd's HTTP API, through the API server
  printf '%s' "$2" >"$BATS_FILE_TMPDIR/body.json"
  kubectl create --raw "$PROXY:2379/proxy/v3/kv/$1" -f "$BATS_FILE_TMPDIR/body.json"
}
range() { etcd range "{\"key\":\"$(b64 "$KEY")\"}"; }
count() {
  local r
  r=$(range) || return 1
  jq -r '.count // "0"' <<<"$r"
}
read_back() {
  local r
  r=$(range) || return 1
  jq -r '.kvs[0].value // ""' <<<"$r" | base64 -d
}

@test "control: etcd answers, and the key does not exist yet" {
  run count
  assert_success
  assert_output 0
}

@test "a key written to etcd is read back with the same value" {
  run etcd put "{\"key\":\"$(b64 "$KEY")\",\"value\":\"$(b64 "$VALUE")\"}"
  assert_success
  run read_back
  assert_output "$VALUE"
}
