#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CRDs and ClusterRoles go only if this run created them (see the end).
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl -n "$NS-kcp" delete rootshards.operator.kcp.io --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete namespace "$NS-kcp" --ignore-not-found --wait=false >/dev/null 2>&1 || true
helm uninstall kcpop-cert-manager --namespace "$NS" >/dev/null 2>&1 || true
kubectl delete clusterrolebinding "kcp-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "kcp-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
# On a long-lived cluster (OpenShift) the run fails on any cluster-scoped
# object it leaves. smoke-test.sh labels what appeared during the run
# (stakater.com/smoke-run) before this runs: remove those CRDs and
# ClusterRoles, never ones that were there before the run, and only those of
# the kcp operator and its cert-manager fixture (by name): the label alone
# also marks anything else that appeared meanwhile, such as RBAC the cluster's
# owners applied.
kubectl get customresourcedefinitions,clusterroles -l stakater.com/smoke-run -o name 2>/dev/null |
  grep -E '^customresourcedefinition\.apiextensions\.k8s\.io/[^/]+\.(operator\.kcp\.io|cert-manager\.io)$|^clusterrole\.rbac\.authorization\.k8s\.io/kcpop-cert-manager' |
  while read -r obj; do
    kubectl delete "$obj" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
