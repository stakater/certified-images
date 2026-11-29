#!/usr/bin/env bash
# Functional test for Prometheus (docs/planning/f1-functional-tests.md).
# Run by scripts/smoke-test.sh once smoke/deploy.sh has it up as pod "prometheus".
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
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
PROXY="/api/v1/namespaces/$NS/pods/prometheus:9090/proxy"

# query <PromQL, URL-encoded>: the value of the first result, or nothing.
query() { kubectl get --raw "$PROXY/api/v1/query?query=$1" | jq -r '.data.result[0].value[1] // ""'; }

kubectl get --raw "$PROXY/api/v1/query?query=vector(1)" >/dev/null || {
  echo "FAIL - Prometheus does not answer queries" >&2
  exit 1
}
none=$(query 'up%7Bjob%3D%22no-such-job%22%7D')
if [ -n "$none" ]; then
  echo "FAIL - a query for a job that does not exist returned '$none'" >&2
  exit 1
fi
echo "ok   - control: a query for a job that does not exist returns nothing"

deadline=$(($(date +%s) + TIMEOUT))
until [ "$(query 'up%7Bjob%3D%22prometheus%22%7D')" = "1" ]; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - up{job=\"prometheus\"} was not 1 within ${TIMEOUT}s: the scrape did not succeed or was not stored" >&2
    exit 1
  fi
  sleep 3
done
echo "ok   - it scraped its target, stored the sample and answers the query: up{job=\"prometheus\"} is 1"

page=$(kubectl get --raw "$PROXY/query") || {
  echo "FAIL - the web UI is not served at /query (was it built into the binary?)" >&2
  exit 1
}
case "$page" in
  *'<div id="root"'*) ;;
  *)
    echo "FAIL - /query does not return the web UI's page" >&2
    exit 1
    ;;
esac
asset=$(grep -o '/assets/[^"]*\.js' <<<"$page" | sed -n '1p')
[ -n "$asset" ] || {
  echo "FAIL - the UI page names no script" >&2
  exit 1
}
kubectl get --raw "$PROXY$asset" >/dev/null || {
  echo "FAIL - the UI's script $asset is not served" >&2
  exit 1
}
echo "ok   - the web UI built into the binary is served, page and script"

# Persistence (ADR-010 layer 3; copied from Hummingbird's "persistence" test
# for Prometheus): what it stored survives a restart, and survives being
# killed. The data directory is a volume that outlives the pod
# (smoke/deploy.sh), so the pod can be removed and made again from its own
# definition.
value_at() { # <unix time>: up{job="prometheus"} as stored at that moment, or nothing
  kubectl get --raw "$PROXY/api/v1/query?query=up%7Bjob%3D%22prometheus%22%7D&time=$1" 2>/dev/null |
    jq -r '.data.result[0].value[1] // ""'
}
restart() { # <extra arguments for kubectl delete>: remove the pod and make it again
  local spec
  spec=$(kubectl -n "$NS" get pod prometheus -o json | jq '{
    apiVersion, kind,
    metadata: { name: .metadata.name, labels: .metadata.labels },
    spec: (.spec | del(.nodeName, .serviceAccount, .serviceAccountName, .tolerations, .priority, .preemptionPolicy,
      .schedulerName, .dnsPolicy, .enableServiceLinks, .terminationGracePeriodSeconds)) }')
  # shellcheck disable=SC2086 # the extra arguments are several words on purpose
  kubectl -n "$NS" delete pod prometheus --wait=true --timeout=90s $1 >/dev/null 2>&1
  # A forced delete returns before the old process is gone; give it a moment
  # to let go of the data directory.
  sleep 5
  printf '%s' "$spec" | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready pod/prometheus --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1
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
    count=$(kubectl get --raw "$PROXY/api/v1/query?query=count_over_time(up%7Bjob%3D%22prometheus%22%7D%5B20s%5D)&time=$t" 2>/dev/null |
      jq -r '.data.result[0].value[1] // "0"')
    if [ "$count" != "0" ] && [ "$(value_at "$t")" = "1" ]; then
      printf '%s' "$t"
      return 0
    fi
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 3
  done
}

before=$(marked) || {
  echo "FAIL - persistence: no stored sample to look for before the restart" >&2
  exit 1
}
restart "" || {
  echo "FAIL - persistence: Prometheus did not come back after being stopped" >&2
  kubectl -n "$NS" logs prometheus --tail=15 >&2 || true
  exit 1
}
if [ "$(value_at "$before")" != "1" ]; then
  echo "FAIL - persistence: the sample stored before a clean restart is gone" >&2
  exit 1
fi
echo "ok   - what it stored before a clean stop is still there after it starts again"

# Killed, with no chance to write anything out: it must replay its
# write-ahead log. Wait for a sample taken since the restart first.
# After 21 seconds, a sample from the last 20 was taken since the restart.
sleep 21
again=$(marked) || {
  echo "FAIL - persistence: no new sample within ${TIMEOUT}s of the restart" >&2
  exit 1
}
restart "--grace-period=0 --force" || {
  echo "FAIL - persistence: Prometheus did not come back after being killed" >&2
  kubectl -n "$NS" logs prometheus --tail=15 >&2 || true
  exit 1
}
if [ "$(value_at "$again")" != "1" ] || [ "$(value_at "$before")" != "1" ]; then
  echo "FAIL - persistence: samples stored before it was killed are gone (before the first restart: '$(value_at "$before")', before the kill: '$(value_at "$again")')" >&2
  exit 1
fi
echo "ok   - what it stored survives being killed: it replays its write-ahead log"
