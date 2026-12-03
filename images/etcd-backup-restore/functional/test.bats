#!/usr/bin/env bats
# Functional test for etcd-backup-restore (ADR-010,
# docs/planning/f1-functional-tests.md), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the etcd pod up, with this image as the
# backup-restore sidecar.
#
# Proves the sidecar does its jobs:
#   - initialisation: etcd only starts once the sidecar has validated the data
#     directory and served the configuration, so a ready pod already shows it;
#     here its health endpoint must also report etcd healthy;
#   - backup: asked for a full snapshot, it takes one that covers a key just
#     written, and reports it as the latest.
# Control: there is no full snapshot at that revision before one is asked for.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PROXY="/api/v1/namespaces/$NS/pods/etcd-smoke-0"
  export KEY=smoke-key
  export VALUE=smoke-value-$$
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
etcd() { # etcd <put|range> <json body>: etcd's HTTP API, through the API server
  printf '%s' "$2" >"$BATS_TEST_TMPDIR/body.json"
  kubectl create --raw "$PROXY:2379/proxy/v3/kv/$1" -f "$BATS_TEST_TMPDIR/body.json"
}
health() {
  local h
  h=$(kubectl get --raw "$PROXY:8080/proxy/healthz") || return 1
  jq -r '.health' <<<"$h"
}
latest() { # the revision the latest full snapshot covers, 0 if there is none
  local s
  s=$(kubectl get --raw "$PROXY:8080/proxy/snapshot/latest") || return 1
  jq -r '.fullSnapshot.lastRevision // 0' <<<"$s"
}

@test "the sidecar reports etcd healthy" {
  run health
  assert_success
  assert_output true
}

@test "control: no full snapshot covers the revision of a key just written" {
  run etcd put "{\"key\":\"$(b64 "$KEY")\",\"value\":\"$(b64 "$VALUE")\"}"
  assert_success
  revision=$(jq -r '.header.revision' <<<"$output")
  assert [ "$revision" -gt 0 ]
  # The next case checks the snapshot against this revision.
  printf '%s' "$revision" >"$BATS_FILE_TMPDIR/revision"
  run latest
  assert_success
  assert [ "$output" -lt "$revision" ]
}

@test "the sidecar took a full snapshot covering the write" {
  revision=$(cat "$BATS_FILE_TMPDIR/revision")
  run kubectl get --raw "$PROXY:8080/proxy/snapshot/full"
  assert_success
  run latest
  assert_success
  assert [ "$output" -ge "$revision" ]
}
