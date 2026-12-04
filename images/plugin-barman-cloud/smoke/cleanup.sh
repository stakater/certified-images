#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CloudNativePG's own cleanup removes the PostgreSQL clusters, its webhook
# configurations, every ClusterRoleBinding whose subject is in the namespace
# (the plugin's included) and the *.cnpg.io CRDs this run created (the
# plugin's included). This removes the rest this run created.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
"$(dirname "$0")/../../cloudnative-pg/smoke/cleanup.sh"
helm uninstall pbc-cert-manager --namespace "$NS" >/dev/null 2>&1 || true
# The plugin's ClusterRoles and cert-manager's CRDs (its chart keeps them on
# uninstall), only if this run created them (labelled stakater.com/smoke-run
# by smoke-test.sh) and only by their names: the label alone also marks
# anything else that appeared meanwhile, such as RBAC the cluster's owners
# applied.
kubectl get customresourcedefinitions,clusterroles -l stakater.com/smoke-run -o name 2>/dev/null |
  grep -E '^customresourcedefinition\.apiextensions\.k8s\.io/[^/]+\.cert-manager\.io$|^clusterrole\.rbac\.authorization\.k8s\.io/(barman-plugin-|plugin-barman-cloud$|pbc-cert-manager)' |
  while read -r obj; do
    kubectl delete "$obj" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
