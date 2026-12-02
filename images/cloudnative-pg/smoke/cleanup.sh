#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CRDs are left in place: on the throwaway cluster used for pull requests they
# go with the cluster, and deleting CRDs on a shared cluster is not something a
# test does. The other cluster-wide names are upstream's own, unchanged.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl -n "$NS" delete clusters.postgresql.cnpg.io --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete mutatingwebhookconfiguration cnpg-mutating-webhook-configuration --ignore-not-found >/dev/null 2>&1 || true
kubectl delete validatingwebhookconfiguration cnpg-validating-webhook-configuration --ignore-not-found >/dev/null 2>&1 || true
for name in $(kubectl get clusterrolebindings -o json 2>/dev/null |
  jq -r --arg ns "$NS" '.items[] | select(any(.subjects[]?; .namespace == $ns)) | .metadata.name'); do
  kubectl delete clusterrolebinding "$name" --ignore-not-found >/dev/null 2>&1 || true
done
