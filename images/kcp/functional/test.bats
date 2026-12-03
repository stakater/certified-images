#!/usr/bin/env bats
# Functional test for kcp (ADR-010), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has kcp up as pod "kcp".
#
# Proves kcp does its job: it creates a workspace on request, the workspace
# becomes Ready, and it is a logical cluster of its own that answers the
# Kubernetes API (it has a "default" namespace).
# Control: the workspace does not exist before it is created, so a pass cannot
# come from something left behind. Its name is unique per run, so a second run
# on the same kcp (and the mutation check, PR #164) checks a workspace that
# truly does not exist yet.
#
# Talks to kcp through "kubectl port-forward", with the admin kubeconfig kcp
# writes into its data directory.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  WS=smoke-$(date +%s)$RANDOM
  export WS
  WORK=$(mktemp -d)
  export WORK
  kubectl -n "$NS" exec kcp -- cat /data/admin.kubeconfig >"$WORK/admin.kubeconfig" || {
    echo "kcp did not write its admin kubeconfig" >&2
    return 1
  }
  # 3>&-: bats waits for fd 3 to close, so a background process must not hold it.
  kubectl -n "$NS" port-forward pod/kcp :6443 >"$WORK/pf.log" 2>&1 3>&- &
  export PF_PID=$!
  local _
  PORT=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    PORT=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$WORK/pf.log" | head -n 1)
    [ -z "$PORT" ] || break
    sleep 1
  done
  [ -n "$PORT" ] || {
    echo "could not forward a port to kcp" >&2
    cat "$WORK/pf.log" >&2
    return 1
  }
  export PORT
}

teardown_file() {
  if [ -n "${PF_PID:-}" ]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  rm -rf "${WORK:-}"
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# kcp's serving certificate is issued for its own addresses; "localhost" is
# among them.
kcp() { # kcp <logical cluster path> <kubectl arguments...>
  local cluster=$1
  shift
  kubectl --kubeconfig "$WORK/admin.kubeconfig" --server "https://127.0.0.1:$PORT/clusters/$cluster" \
    --tls-server-name localhost "$@"
}
phase() { kcp root get workspace "$WS" -o jsonpath='{.status.phase}' 2>/dev/null || true; }
ready() { [ "$(phase)" = Ready ]; }

@test "control: kcp serves workspaces, and workspace smoke does not exist yet" {
  run kcp root get workspace "$WS"
  assert_failure
  run kcp root get workspaces
  assert_success
}

@test "kcp created workspace smoke and it is Ready" {
  kcp root apply -f - >/dev/null <<YAML
apiVersion: tenancy.kcp.io/v1alpha1
kind: Workspace
metadata:
  name: $WS
spec:
  type:
    name: universal
    path: root
YAML
  eventually "$TIMEOUT" ready || true
  run phase
  assert_output Ready
}

@test "the workspace is a logical cluster of its own: it has a default namespace" {
  run kcp "root:$WS" get namespace default
  assert_success
}
