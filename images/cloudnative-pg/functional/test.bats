#!/usr/bin/env bats
# Functional test for the CloudNativePG operator (ADR-010), in bats: the
# harness spike of story T.2 (SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the operator up in the namespace, which enforces
# restricted pod security.
#
# Controls: no PostgreSQL pod exists before the Cluster does, the refused
# Cluster creates nothing, and the standby is checked to be a standby.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PG=${POSTGRESQL_IMAGE:?POSTGRESQL_IMAGE must be set (tools.env)}
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

instances() { kubectl -n "$NS" get pods -l cnpg.io/cluster=pg,cnpg.io/podRole=instance -o name 2>/dev/null | sed 's#^pod/##'; }
field() { kubectl -n "$NS" get clusters.postgresql.cnpg.io pg -o jsonpath="$1" 2>/dev/null || true; }
sql() { kubectl -n "$NS" exec "$1" -c postgres -- psql -X -d app -tAc "$2" 2>/dev/null; }
healthy() { [ "$(field '{.status.phase}')/$(field '{.status.readyInstances}')" = "Cluster in healthy state/2" ]; }
primary() { field '{.status.currentPrimary}'; }
standby() { instances | grep -vx "$(primary)" | head -n 1; }
rw_target() {
  kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=pg-rw -o json |
    jq -r '[.items[].endpoints[]? | select(.conditions.ready) | .targetRef.name] | unique | join(",")'
}
# Conditions for eventually: functions, so each try asks the cluster again.
is_primary() { [ "$(primary)" = "$1" ]; }
standby_rows() { [ "$(sql "$(standby)" 'select count(*) from functional')" = "$1" ]; }
rejoined() { [ "$(sql "$1" 'select count(*) || pg_is_in_recovery()::text from functional')" = 2true ]; }
no_instances() { [ -z "$(instances)" ]; }
# Red Hat's image runs PostgreSQL as user 999, not the 26 the operator assumes.
apply_cluster() { # <name> <extra spec as JSON>
  jq -n --arg name "$1" --arg pg "$PG" --argjson extra "$2" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $name },
    spec: ({ instances: 2, imageName: $pg, postgresUID: 999, postgresGID: 999,
             storage: { size: "1Gi" }, bootstrap: { initdb: { database: "app", owner: "app" } } } + $extra) }' |
    kubectl -n "$NS" apply -f -
}

@test "control: no PostgreSQL pod before the Cluster" {
  run instances
  assert_output ""
}

@test "the webhook refuses a Cluster that sets a parameter the operator owns, and nothing is created" {
  run apply_cluster refused '{"postgresql":{"parameters":{"port":"5433"}}}'
  assert_failure
  assert_output --partial "Can't set fixed configuration parameter"
  run kubectl -n "$NS" get clusters.postgresql.cnpg.io refused
  assert_failure
}

@test "two instances on Red Hat's PostgreSQL: a primary and a standby, both bootstrapped by the image under test; pg-rw points at the primary" {
  apply_cluster pg '{}'
  eventually $((TIMEOUT * 4)) healthy
  for p in $(instances); do
    run kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.initContainers[?(@.name=="bootstrap-controller")].image}'
    assert_output "$IMAGE"
  done
  run sql "$(standby)" 'select pg_is_in_recovery()'
  assert_output t
  run rw_target
  assert_output "$(primary)"
}

@test "a row written on the primary reaches the standby" {
  sql "$(primary)" 'create table functional (x int); insert into functional values (1)'
  eventually "$TIMEOUT" standby_rows 1
  run sql "$(standby)" 'select count(*) from functional'
  assert_output 1
}

@test "failover: deleting the primary's pod promotes the standby, moves pg-rw to it, it takes a write, and the old primary rejoins as its standby" {
  old=$(primary) new=$(standby)
  kubectl -n "$NS" delete pod "$old" --wait=false
  eventually "$TIMEOUT" is_primary "$new"
  eventually "$TIMEOUT" sql "$new" 'insert into functional values (2)'
  eventually $((TIMEOUT * 4)) healthy
  run rw_target
  assert_output "$new"
  eventually "$TIMEOUT" rejoined "$old"
}

@test "deleting the Cluster removes its pods" {
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io pg --wait=false
  eventually "$TIMEOUT" no_instances
}
