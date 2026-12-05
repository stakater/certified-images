#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). CRDs and ClusterRoles go only if this run
# created them (see the end).
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
# Groups are cluster-scoped. The test removes its own; this catches any a
# failed run left, by where they were synced from: this namespace's Keycloak.
kubectl get groups.user.openshift.io -o json 2>/dev/null |
  jq -r --arg host "keycloak.$NS.svc:8080" \
    '.items[] | select(.metadata.annotations["group-sync-operator.redhat-cop.io/sync.source.host"] == $host) | .metadata.name' |
  while read -r group; do
    kubectl delete groups.user.openshift.io "$group" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
kubectl delete clusterrolebinding "group-sync-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "group-sync-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
# On a long-lived cluster (OpenShift) the run fails on any cluster-scoped
# object it leaves. smoke-test.sh labels what appeared during the run
# (stakater.com/smoke-run) before this runs: remove those CRDs and
# ClusterRoles, never ones that were there before the run, and only the two
# CRDs this deploy installs (by name): the label alone also marks anything
# else that appeared meanwhile, such as RBAC the cluster's owners applied.
kubectl get customresourcedefinitions -l stakater.com/smoke-run -o name 2>/dev/null |
  grep -E '^customresourcedefinition\.apiextensions\.k8s\.io/(groupsyncs\.redhatcop\.redhat\.io|groups\.user\.openshift\.io)$' |
  while read -r obj; do
    kubectl delete "$obj" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
