#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CRDs and ClusterRoles go only if this run created them (see the end).
# The other cluster-wide names are upstream's own, unchanged.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl -n "$NS" delete clusters.postgresql.cnpg.io --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete mutatingwebhookconfiguration cnpg-mutating-webhook-configuration --ignore-not-found >/dev/null 2>&1 || true
kubectl delete validatingwebhookconfiguration cnpg-validating-webhook-configuration --ignore-not-found >/dev/null 2>&1 || true
for name in $(kubectl get clusterrolebindings -o json 2>/dev/null |
  jq -r --arg ns "$NS" '.items[] | select(any(.subjects[]?; .namespace == $ns)) | .metadata.name'); do
  kubectl delete clusterrolebinding "$name" --ignore-not-found >/dev/null 2>&1 || true
done
# On a long-lived cluster (OpenShift) the run fails on any cluster-scoped
# object it leaves. smoke-test.sh labels what appeared during the run
# (stakater.com/smoke-run) before this runs: remove those CRDs and
# ClusterRoles, never ones that were there before the run, and only those of
# CloudNativePG (by name): the label alone also marks anything else that
# appeared meanwhile, such as RBAC the cluster's owners applied.
kubectl get customresourcedefinitions,clusterroles -l stakater.com/smoke-run -o name 2>/dev/null |
  grep -E '^customresourcedefinition\.apiextensions\.k8s\.io/[^/]+\.cnpg\.io$|^clusterrole\.rbac\.authorization\.k8s\.io/cnpg-' |
  while read -r obj; do
    kubectl delete "$obj" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
