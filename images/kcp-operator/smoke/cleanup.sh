#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CRDs are left in place: on the throwaway cluster used for pull requests they
# go with the cluster, and deleting CRDs on a shared cluster is not something a
# test does.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl -n "$NS-kcp" delete rootshards.operator.kcp.io --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete namespace "$NS-kcp" --ignore-not-found --wait=false >/dev/null 2>&1 || true
helm uninstall kcpop-cert-manager --namespace "$NS" >/dev/null 2>&1 || true
kubectl delete clusterrolebinding "kcp-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "kcp-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
