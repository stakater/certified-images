#!/usr/bin/env bats
# Functional test for prometheus-config-reloader (ADR-010), in bats (story
# T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has pod "prometheus" up: our own
# Prometheus with the image under test as its sidecar, both reading the
# ConfigMap prometheus-config.
#
# Proves the reloader does its job: when the configuration changes, Prometheus
# is made to load it, by a reload and not a restart, and the reloader reports
# the reload it made.
#   - The change is an external label with a value new to this run, so a run
#     in the same namespace cannot pass on what an earlier one left.
#   - Prometheus here reloads only when asked to (--web.enable-lifecycle, no
#     auto-reload), and only the reloader asks.
# Control: before the change, the value is not in Prometheus's configuration.
# bats runs the cases in this order; each starts from what the last left. What
# is read before the change is kept in BATS_FILE_TMPDIR.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PROM="/api/v1/namespaces/$NS/pods/prometheus:9090/proxy"
  export RELOADER="/api/v1/namespaces/$NS/pods/prometheus:8080/proxy"
  export MARK="run-$(date +%s)-$RANDOM"
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# metric <proxy path> <name>: the sum of a metric's samples, as a plain number.
metric() {
  local out
  out=$(kubectl get --raw "$1/metrics") || return 1
  awk -v n="$2" '$1 == n || index($1, n "{") == 1 { s += $NF; found = 1 } END { if (!found) exit 1; printf "%.3f\n", s }' <<<"$out"
}
greater() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }
restarts() { kubectl -n "$NS" get pod prometheus -o jsonpath='{.status.containerStatuses[?(@.name=="prometheus")].restartCount}'; }
loaded_config() { kubectl get --raw "$PROM/api/v1/status/config" | jq -r '.data.yaml'; }
has_mark() {
  local out
  out=$(loaded_config) || return 1
  grep -qF -- "$MARK" <<<"$out"
}

@test "control: Prometheus serves its configuration, and this run's value is not in it" {
  run loaded_config
  assert_success
  assert_output --partial 'job_name: prometheus'
  refute_output --partial "$MARK"
  # What the next cases compare against.
  restarts >"$BATS_FILE_TMPDIR/restarts"
  metric "$PROM" prometheus_config_last_reload_success_timestamp_seconds >"$BATS_FILE_TMPDIR/prom-reloaded"
  metric "$RELOADER" reloader_reloads_total >"$BATS_FILE_TMPDIR/reloads"
}

@test "a changed ConfigMap reaches Prometheus: its loaded configuration shows the new external label" {
  kubectl -n "$NS" create configmap prometheus-config --dry-run=client -o yaml --from-literal=prometheus.yml="global:
  scrape_interval: 15s
  external_labels:
    reload_check: $MARK
scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: [\"localhost:9090\"]
" | kubectl -n "$NS" apply -f - >/dev/null
  # The kubelet updates a ConfigMap volume on its own schedule, up to a minute
  # or two later.
  eventually $((TIMEOUT * 2)) has_mark || {
    kubectl -n "$NS" logs prometheus -c config-reloader --tail=10 >&2 || true
    fail "Prometheus's configuration did not show reload_check: $MARK within $((TIMEOUT * 2))s"
  }
}

@test "it was a reload, not a restart: Prometheus did not restart and its last successful reload is newer" {
  run restarts
  assert_output "$(cat "$BATS_FILE_TMPDIR/restarts")"
  run metric "$PROM" prometheus_config_last_reload_successful
  assert_output 1.000
  run metric "$PROM" prometheus_config_last_reload_success_timestamp_seconds
  assert_success
  greater "$output" "$(cat "$BATS_FILE_TMPDIR/prom-reloaded")" ||
    fail "Prometheus's last successful reload ($output) is not newer than before the change ($(cat "$BATS_FILE_TMPDIR/prom-reloaded"))"
}

@test "the reloader reports the reload it made, and that it succeeded" {
  run metric "$RELOADER" reloader_reloads_total
  assert_success
  greater "$output" "$(cat "$BATS_FILE_TMPDIR/reloads")" ||
    fail "reloader_reloads_total ($output) did not go up from $(cat "$BATS_FILE_TMPDIR/reloads")"
  run metric "$RELOADER" reloader_last_reload_successful
  assert_output 1.000
}
