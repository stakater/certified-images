#!/usr/bin/env bash
# Functional test for kubectl (ADR-010).
# Run by scripts/smoke-test.sh once smoke/deploy.sh has made the service
# account "kubectl" (may get, list and patch ConfigMaps in the namespace).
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
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}

# shellcheck disable=SC2016 # expanded inside the job, not here
SCRIPT='set -euo pipefail
n=$(kubectl get configmaps -l stakater.com/functional=approver --no-headers -o custom-columns=N:.metadata.name | awk "END { print NR }")
echo "found $n"
for cm in $(kubectl get configmaps -l stakater.com/functional=approver -o name); do
  if kubectl get "$cm" -o jsonpath="{.data.approved}" | grep -qx false; then
    kubectl patch "$cm" --type=json -p="[{\"op\":\"replace\",\"path\":\"/data/approved\",\"value\":\"true\"}]" >/dev/null
    echo "approved $cm"
  fi
done'

approved() { kubectl -n "$NS" get configmap "$1" -o jsonpath='{.data.approved}'; }

run_job() { # <name> <service account>: run the script; print "succeeded" or "failed"
  jq -n --arg name "$1" --arg sa "$2" --arg image "$IMAGE" --arg script "$SCRIPT" '{
    apiVersion: "batch/v1", kind: "Job", metadata: { name: $name },
    spec: { backoffLimit: 0, template: { spec: {
      restartPolicy: "Never", serviceAccountName: $sa,
      securityContext: { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } },
      containers: [ { name: "job", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/bash", "-c", $script ],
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

kubectl -n "$NS" create serviceaccount nobody >/dev/null
for cm in pending:approver:false done:approver:true unlabelled::false; do
  name=${cm%%:*} rest=${cm#*:} label=${rest%%:*} value=${rest#*:}
  kubectl -n "$NS" create configmap "$name" --from-literal=approved="$value" >/dev/null
  [ -z "$label" ] || kubectl -n "$NS" label configmap "$name" stakater.com/functional=approver >/dev/null
done

# Control: no permissions, no change.
result=$(run_job no-permission nobody)
logs=$(kubectl -n "$NS" logs job/no-permission 2>&1 || true)
if [ "$result" != failed ] || ! printf '%s' "$logs" | grep -q Forbidden; then
  echo "FAIL - control: the job without permissions should fail with Forbidden; it $result: $(printf '%s' "$logs" | tail -n 3)" >&2
  exit 1
fi
[ "$(approved pending)" = false ] || {
  echo "FAIL - control: the job without permissions changed a ConfigMap" >&2
  exit 1
}
echo "ok   - control: as a service account without permissions the job fails with Forbidden and changes nothing"

result=$(run_job approver kubectl)
logs=$(kubectl -n "$NS" logs job/approver 2>&1 || true)
[ "$result" = succeeded ] || {
  echo "FAIL - the approver job $result: $(printf '%s' "$logs" | tail -n 5)" >&2
  exit 1
}
printf '%s\n' "$logs" | grep -qx 'found 2' || {
  echo "FAIL - the script should count 2 labelled ConfigMaps with awk; it said: $(printf '%s' "$logs" | head -n 1)" >&2
  exit 1
}
[ "$(approved pending)" = true ] || {
  echo "FAIL - the labelled ConfigMap that was pending is still '$(approved pending)'" >&2
  exit 1
}
[ "$(printf '%s\n' "$logs" | grep -c '^approved ')" = 1 ] || {
  echo "FAIL - the job should approve exactly one ConfigMap: $logs" >&2
  exit 1
}
echo "ok   - a bash job lists, counts (awk), filters (grep) and patches ConfigMaps through the API: the pending one is approved"
[ "$(approved unlabelled)" = false ] || {
  echo "FAIL - control: the ConfigMap without the label was changed" >&2
  exit 1
}
echo "ok   - control: the ConfigMap without the label is left alone"
