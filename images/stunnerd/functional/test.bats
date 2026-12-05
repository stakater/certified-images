#!/usr/bin/env bats
# Functional test for stunnerd (ADR-010, issue #120): it relays media through
# TURN to the backend its configuration allows, and to nothing else.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has stunnerd up behind a Service, with two UDP echo
# servers next to it: "echo", the one backend of its configuration, and
# "other", which no route names.
#
# A TURN client (mediactl, MEDIACTL_IMAGE in tools.env) allocates a relay on
# stunnerd and sends UDP packets through it to a peer; it succeeds only if the
# echoes come back.
# Controls, first: with a wrong password nothing is relayed, and to "other"
# nothing is relayed. Then the same client, to "echo", gets its echoes.
# Every client pod carries this run's id and is removed after it ran, so the
# test passes again in the same namespace (scripts/smoke-test.sh runs it
# twice, then once more with stunnerd replaced by a do-nothing image, where it
# must fail).
# bats runs the cases in this order.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export UID_=${TEST_RUN_AS_USER:-}
  RUN=$(date +%s)
  SERVER="$(kubectl -n "$NS" get service stunnerd -o jsonpath='{.spec.clusterIP}'):3478"
  ECHO="$(kubectl -n "$NS" get pod echo -o jsonpath='{.status.podIP}'):9001"
  OTHER="$(kubectl -n "$NS" get pod other -o jsonpath='{.status.podIP}'):9001"
  export RUN SERVER ECHO OTHER
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

@test "control: with a wrong password, nothing is relayed to the echo server" {
  run turn_relay "$NS" "turn-badpass-$RUN" "$SERVER" user-1 wrong-password "$ECHO" "$UID_"
  assert_failure
}

@test "control: to a peer no route allows, nothing is relayed" {
  run turn_relay "$NS" "turn-other-$RUN" "$SERVER" user-1 pass-1 "$OTHER" "$UID_"
  assert_failure
}

@test "a TURN client relays UDP through stunnerd to the echo server its route allows, and gets the echoes back" {
  run turn_relay "$NS" "turn-echo-$RUN" "$SERVER" user-1 pass-1 "$ECHO" "$UID_"
  assert_success
}
