#!/usr/bin/env bash
# Functional test for the CloudNativePG operator (ADR-010).
# Run by scripts/smoke-test.sh once smoke/deploy.sh has the operator up in the
# namespace, which enforces restricted pod security.
#
# Proves the operator does its main jobs:
#   - its webhook refuses a Cluster that sets a parameter the operator owns;
#   - given a Cluster of two instances on Red Hat's hardened PostgreSQL image
#     (POSTGRESQL_IMAGE in tools.env), it creates a primary and a streaming
#     replica, each started by our image (the operator runs itself as the
#     bootstrap-controller init container of every PostgreSQL pod), and points
#     the read-write service at the primary;
#   - a row written on the primary reaches the replica;
#   - when the primary's pod is deleted, it promotes the replica, moves the
#     read-write service to it, accepts writes there, and brings the old
#     primary back as a replica that has the new row;
#   - when the Cluster is deleted, its pods go.
# Control: no PostgreSQL pod exists before the Cluster does, and the refused
# Cluster creates nothing.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
PG=${POSTGRESQL_IMAGE:?POSTGRESQL_IMAGE must be set (tools.env): the PostgreSQL the operator is asked to run}

instances() { kubectl -n "$NS" get pods -l cnpg.io/cluster=pg,cnpg.io/podRole=instance -o name 2>/dev/null; }
field() { kubectl -n "$NS" get clusters.postgresql.cnpg.io pg -o jsonpath="$1" 2>/dev/null || true; }
sql() { # <pod> <statement>: run as the database superuser over the pod's own socket
  kubectl -n "$NS" exec "$1" -c postgres -- psql -X -d app -tAc "$2" 2>/dev/null
}
fail() {
  echo "FAIL - $*" >&2
  kubectl -n "$NS" get clusters.postgresql.cnpg.io,pods -o wide >&2 || true
  kubectl -n "$NS" logs deployment/cnpg-controller-manager --tail=15 >&2 || true
  exit 1
}
wait_healthy() { # <what>: two ready instances and a healthy phase, within TIMEOUT*4
  local deadline=$(($(date +%s) + TIMEOUT * 4)) state=""
  while :; do
    state="$(field '{.status.phase}')/$(field '{.status.readyInstances}')"
    [ "$state" = "Cluster in healthy state/2" ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && fail "$1: the Cluster is '$state' after $((TIMEOUT * 4))s, expected 'Cluster in healthy state/2'"
    sleep 3
  done
}
rw_target() { # the pod the read-write service sends traffic to
  kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=pg-rw -o json |
    jq -r '[.items[].endpoints[]? | select(.conditions.ready) | .targetRef.name] | unique | join(",")'
}

[ -z "$(instances)" ] || fail "control: a PostgreSQL pod exists before the Cluster was created"
echo "ok   - control: no PostgreSQL pod before the Cluster"

# Red Hat's image runs PostgreSQL as user 999, not the 26 the operator assumes.
cluster() { # <name> <extra spec as JSON>
  jq -n --arg name "$1" --arg pg "$PG" --argjson extra "$2" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $name },
    spec: ({
      instances: 2, imageName: $pg,
      postgresUID: 999, postgresGID: 999,
      storage: { size: "1Gi" },
      bootstrap: { initdb: { database: "app", owner: "app" } }
    } + $extra) }'
}

# 1. The webhook. "port" is a parameter the operator sets itself.
refusal=$(cluster refused '{"postgresql":{"parameters":{"port":"5433"}}}' | kubectl -n "$NS" apply -f - 2>&1 >/dev/null || true)
case "$refusal" in
  *"Can't set fixed configuration parameter"*) ;;
  *) fail "the webhook did not refuse a Cluster that sets the fixed parameter 'port' (got: ${refusal:-accepted})" ;;
esac
kubectl -n "$NS" get clusters.postgresql.cnpg.io refused >/dev/null 2>&1 && fail "control: the refused Cluster exists"
echo "ok   - the webhook refuses a Cluster that sets a parameter the operator owns, and nothing is created"

# 2. A primary and a replica.
cluster pg '{}' | kubectl -n "$NS" apply -f - >/dev/null
wait_healthy "start"
primary=$(field '{.status.currentPrimary}')
replica=""
for p in $(instances); do
  p=${p#pod/}
  init=$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.initContainers[?(@.name=="bootstrap-controller")].image}')
  [ "$init" = "$IMAGE" ] || fail "$p was bootstrapped by '$init', not the image under test"
  [ "$p" = "$primary" ] || replica=$p
done
[ -n "$primary" ] && [ -n "$replica" ] || fail "expected a primary and a replica, got primary '$primary' and replica '$replica'"
[ "$(sql "$replica" 'select pg_is_in_recovery()')" = "t" ] || fail "$replica is not a standby"
[ "$(rw_target)" = "$primary" ] || fail "the read-write service points at '$(rw_target)', not the primary $primary"
echo "ok   - two instances on $PG: primary $primary, standby $replica, both bootstrapped by the image under test; pg-rw points at the primary"

# 3. Replication.
sql "$primary" 'create table functional (x int); insert into functional values (1)' >/dev/null ||
  fail "could not write on the primary $primary"
deadline=$(($(date +%s) + TIMEOUT))
until [ "$(sql "$replica" 'select count(*) from functional')" = "1" ]; do
  [ "$(date +%s)" -ge "$deadline" ] && fail "a row written on $primary did not reach $replica within ${TIMEOUT}s"
  sleep 2
done
echo "ok   - a row written on the primary reached the standby"

# 4. Failover.
old=$primary
kubectl -n "$NS" delete pod "$old" --wait=false >/dev/null
deadline=$(($(date +%s) + TIMEOUT))
until [ "$(field '{.status.currentPrimary}')" = "$replica" ]; do
  [ "$(date +%s)" -ge "$deadline" ] && fail "the standby $replica was not promoted within ${TIMEOUT}s of deleting $old"
  sleep 2
done
deadline=$(($(date +%s) + TIMEOUT))
until sql "$replica" 'insert into functional values (2)' >/dev/null; do
  [ "$(date +%s)" -ge "$deadline" ] && fail "the new primary $replica did not accept a write within ${TIMEOUT}s"
  sleep 2
done
wait_healthy "after failover"
[ "$(rw_target)" = "$replica" ] || fail "after failover pg-rw points at '$(rw_target)', not the new primary $replica"
deadline=$(($(date +%s) + TIMEOUT))
until [ "$(sql "$old" 'select count(*) || pg_is_in_recovery()::text from functional')" = "2true" ]; do
  [ "$(date +%s)" -ge "$deadline" ] && fail "$old did not come back as a standby with the row written after failover"
  sleep 2
done
echo "ok   - deleting the primary's pod: $replica was promoted, pg-rw moved to it, it took a write, and $old came back as its standby with that row"

# 5. Deleting the Cluster removes its pods.
kubectl -n "$NS" delete clusters.postgresql.cnpg.io pg --wait=false >/dev/null
deadline=$(($(date +%s) + TIMEOUT))
while [ -n "$(instances)" ]; do
  [ "$(date +%s)" -ge "$deadline" ] && fail "PostgreSQL pods are still there ${TIMEOUT}s after the Cluster was deleted"
  sleep 3
done
echo "ok   - deleting the Cluster removed its pods"
