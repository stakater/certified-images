#!/usr/bin/env bats
# Functional test for kubectl (ADR-010), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has made the service account "kubectl" (may get, list
# and patch ConfigMaps in the namespace).
#
# Proves the image does what SCO's jobs use it for. Those jobs are bash loops
# around get and patch (the install-plan approver), with grep and awk (OpenBao's
# certificate rotation). Here, as a Job under restricted pod security:
#   - a bash script finds the ConfigMaps carrying a label, counts them with
#     awk, keeps those not yet approved with grep, and patches each to approved;
#   - only those are changed.
# Controls: a ConfigMap without the label is left alone; and the same Job run
# as a service account with no permissions fails with Forbidden and changes
# nothing.
# Every object it makes carries a suffix unique to this run, so it can run
# again in the same namespace (scripts/smoke-test.sh does, T.2, SA-9845) and
# each control checks this run's objects, not the last run's.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
  export LABEL=approver-$RUN
  kubectl -n "$NS" create serviceaccount "nobody-$RUN" >/dev/null
  local cm name rest label value
  for cm in pending:approver:false done:approver:true unlabelled::false; do
    name=${cm%%:*}-$RUN rest=${cm#*:} label=${rest%%:*} value=${rest#*:}
    kubectl -n "$NS" create configmap "$name" --from-literal=approved="$value" >/dev/null
    [ -z "$label" ] || kubectl -n "$NS" label configmap "$name" stakater.com/functional="$LABEL" >/dev/null
  done
}

teardown_file() {
  kubectl -n "$NS" delete job "no-permission-$RUN" "approver-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "pending-$RUN" "done-$RUN" "unlabelled-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete serviceaccount "nobody-$RUN" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# shellcheck disable=SC2016 # expanded inside the job, not here
SCRIPT='set -euo pipefail
n=$(kubectl get configmaps -l "stakater.com/functional=$LABEL" --no-headers -o custom-columns=N:.metadata.name | awk "END { print NR }")
echo "found $n"
for cm in $(kubectl get configmaps -l "stakater.com/functional=$LABEL" -o name); do
  if kubectl get "$cm" -o jsonpath="{.data.approved}" | grep -qx false; then
    kubectl patch "$cm" --type=json -p="[{\"op\":\"replace\",\"path\":\"/data/approved\",\"value\":\"true\"}]" >/dev/null
    echo "approved $cm"
  fi
done'

approved() { kubectl -n "$NS" get configmap "$1" -o jsonpath='{.data.approved}'; }

run_job() { # <name> <service account>: run the script; print "succeeded" or "failed"
  jq -n --arg name "$1" --arg sa "$2" --arg image "$IMAGE" --arg script "$SCRIPT" --arg label "$LABEL" '{
    apiVersion: "batch/v1", kind: "Job", metadata: { name: $name },
    spec: { backoffLimit: 0, template: { spec: {
      restartPolicy: "Never", serviceAccountName: $sa,
      securityContext: { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } },
      containers: [ { name: "job", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/bash", "-c", $script ], env: [ { name: "LABEL", value: $label } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ]
    } } } }' | kubectl -n "$NS" apply -f - >/dev/null
  local deadline=$(($(date +%s) + TIMEOUT)) s f
  while :; do
    s=$(kubectl -n "$NS" get job "$1" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)
    f=$(kubectl -n "$NS" get job "$1" -o jsonpath='{.status.failed}' 2>/dev/null || true)
    [ "${s:-0}" -ge 1 ] && { echo succeeded; return; }
    [ "${f:-0}" -ge 1 ] && { echo failed; return; }
    [ "$(date +%s)" -ge "$deadline" ] && { echo "timed out"; return; }
    sleep 2
  done
}

@test "control: as a service account without permissions the job fails with Forbidden and changes nothing" {
  run run_job "no-permission-$RUN" "nobody-$RUN"
  assert_output failed
  run kubectl -n "$NS" logs "job/no-permission-$RUN"
  assert_output --partial Forbidden
  run approved "pending-$RUN"
  assert_output false
}

@test "a bash job lists, counts (awk), filters (grep) and patches ConfigMaps through the API: the pending one is approved" {
  run run_job "approver-$RUN" kubectl
  assert_output succeeded
  run kubectl -n "$NS" logs "job/approver-$RUN"
  assert_line 'found 2'
  assert_line "approved configmap/pending-$RUN"
  assert_equal "$(printf '%s\n' "$output" | grep -c '^approved ')" 1
  run approved "pending-$RUN"
  assert_output true
}

@test "control: the ConfigMap without the label is left alone" {
  run approved "unlabelled-$RUN"
  assert_output false
}
