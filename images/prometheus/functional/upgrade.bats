#!/usr/bin/env bats
# Upgrade test for Prometheus (story T.2 step 2, ADR-010): the previous
# published release (TEST_PREVIOUS_IMAGE) runs with its time series database on
# a persistent volume and stores samples of a recording rule whose value is
# this run's number; the pod is then started again from this build
# (TEST_IMAGE) on the same volume, with the same configuration. This build must
# answer a query at a moment before it started with the value the previous
# release stored (read back from the previous release's write-ahead log and
# blocks), and must scrape new samples.
# Run by scripts/smoke-test.sh after the functional test, with the pod of
# smoke/deploy.sh under its own name. Re-runnable: every name carries this
# run's number.
# Control: the series does not exist before the previous release writes it.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PREVIOUS=${TEST_PREVIOUS_IMAGE:?TEST_PREVIOUS_IMAGE must be set}
  export NEW=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN="$(date +%s)$RANDOM"
  export RUN
  export NAME="prom-up-$RUN"
  export CONFIG="$NAME-config"
  export PROXY="/api/v1/namespaces/$NS/pods/$NAME:9090/proxy"
  export MARKER="upgrade_marker{run=\"$RUN\"}"
  export DEPLOY="$BATS_TEST_DIRNAME/../smoke/deploy.sh"
  # A moment before the previous release exists, for the control.
  date +%s >"$BATS_FILE_TMPDIR/before"
  # The image's own configuration (scrape itself), plus a recording rule that
  # stores this run's number every 5 seconds.
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: $CONFIG
data:
  prometheus.yml: |
    global:
      scrape_interval: 5s
      evaluation_interval: 5s
    rule_files: [/etc/prometheus/rules.yml]
    scrape_configs:
      - job_name: prometheus
        static_configs:
          - targets: ["localhost:9090"]
  rules.yml: |
    groups:
      - name: upgrade
        rules:
          - record: upgrade_marker
            expr: vector($RUN)
            labels:
              run: "$RUN"
YAML
}

teardown_file() {
  kubectl -n "$NS" delete pod "$NAME" --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$NAME-data" configmap "$CONFIG" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# deploy <image>: the Prometheus pod of smoke/deploy.sh, on the claim and with
# the configuration above. Its own "ok" lines are kept out of bats's output,
# and shown if it fails.
deploy() {
  if ! PROMETHEUS_SMOKE_NAME="$NAME" PROMETHEUS_CONFIG="$CONFIG" TEST_IMAGE="$1" "$DEPLOY" >"$BATS_FILE_TMPDIR/deploy.log" 2>&1; then
    sed 's/^/# /' "$BATS_FILE_TMPDIR/deploy.log"
    return 1
  fi
}
image() { kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.spec.containers[0].image}'; }
# value_at <PromQL> <unix time>: the value of the first result at that moment,
# or nothing.
value_at() {
  local q
  q=$(jq -rn --arg q "$1" '$q | @uri')
  kubectl get --raw "$PROXY/api/v1/query?query=$q&time=$2" | jq -r '.data.result[0].value[1] // ""'
}
# marked: a moment (unix time) at which the marker the previous release stored
# has this run's value.
marked() {
  local t
  t=$(date +%s)
  [ "$(value_at "$MARKER" "$t")" = "$RUN" ] && printf '%s' "$t"
}
# scraped_since <unix time>: this build has scraped itself since that moment.
scraped_since() {
  local ts
  ts=$(value_at 'timestamp(up{job="prometheus"} == 1)' "$(date +%s)") || return 1
  [ -n "$ts" ] && [ "${ts%%.*}" -gt "$1" ]
}

@test "the previous release runs Prometheus with its data on a persistent volume" {
  run deploy "$PREVIOUS"
  assert_success
  run image
  assert_output "$PREVIOUS"
}

@test "control: the series does not exist before the previous release writes it" {
  run value_at "$MARKER" "$(cat "$BATS_FILE_TMPDIR/before")"
  assert_success
  assert_output ""
}

@test "the previous release stores samples of the marker, with this run's value" {
  t=$(eventually "$TIMEOUT" marked) || fail "the previous release did not store the marker within ${TIMEOUT}s"
  printf '%s' "$t" >"$BATS_FILE_TMPDIR/marked"
}

@test "started again from this build on the same volume, Prometheus is up" {
  date +%s >"$BATS_FILE_TMPDIR/switched"
  run kubectl -n "$NS" delete pod "$NAME" --wait=true --timeout=120s
  assert_success
  run deploy "$NEW"
  assert_success
  run image
  assert_output "$NEW"
}

@test "this build answers a query at a moment before it started with the value the previous release stored" {
  run value_at "$MARKER" "$(cat "$BATS_FILE_TMPDIR/marked")"
  assert_success
  assert_output "$RUN"
}

@test "this build scrapes new samples" {
  run eventually "$TIMEOUT" scraped_since "$(cat "$BATS_FILE_TMPDIR/switched")"
  assert_success
}
