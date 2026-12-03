#!/usr/bin/env bats
# Functional test for etcd-druid (ADR-010, docs/planning/f1-functional-tests.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the operator up.
#
# Proves the operator does its job: given an Etcd resource, it creates the
# StatefulSet for that etcd cluster, owned by the Etcd.
# Control: the namespace has no StatefulSet before the Etcd exists, so a pass
# cannot come from something left behind. So the test removes the Etcd it
# made, and waits until its StatefulSet is gone, before it ends: a second run
# (and the mutation check, PR #164) starts from an empty namespace.
#
# It does not prove that etcd itself runs. The etcd pods use other images
# (etcd-wrapper, etcd-backup-restore), which this factory does not build yet.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export NAME=etcd-smoke
}

# The operator must still run here: the Etcd's finalizer is its own.
teardown_file() {
  kubectl -n "$NS" delete etcd "$NAME" --ignore-not-found --timeout="$((TIMEOUT * 2))s" >/dev/null || return 1
  kubectl -n "$NS" wait --for=delete "statefulset/$NAME" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "StatefulSet $NAME is still there after its Etcd was removed" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# kubectl says "No resources found" on stderr; only the names are compared.
statefulsets() { kubectl -n "$NS" get statefulsets -o name 2>/dev/null; }
has_statefulset() { kubectl -n "$NS" get statefulset "$NAME" >/dev/null 2>&1; }

@test "control: no StatefulSet exists before the Etcd is created" {
  run statefulsets
  assert_success
  assert_output ""
}

@test "the operator created StatefulSet etcd-smoke, owned by the Etcd" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: druid.gardener.cloud/v1alpha1
kind: Etcd
metadata:
  name: $NAME
spec:
  replicas: 1
  labels:
    app: $NAME
  etcd: {}
  backup: {}
YAML
  eventually "$TIMEOUT" has_statefulset || {
    kubectl -n "$NS" get etcd "$NAME" -o jsonpath='{.status.lastOperation}{"\n"}{.status.lastErrors}{"\n"}' >&2 || true
    fail "the operator did not create StatefulSet $NAME within ${TIMEOUT}s"
  }
  run kubectl -n "$NS" get statefulset "$NAME" -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}'
  assert_success
  assert_output "Etcd/$NAME"
}
