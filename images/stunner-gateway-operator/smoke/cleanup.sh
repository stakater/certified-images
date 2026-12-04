#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). CRDs are left in place: on the throwaway cluster used for pull
# requests they go with the cluster, and deleting CRDs on a shared cluster is
# not something a test does.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
# GatewayClasses and Dataplanes are cluster-scoped. The test removes its own;
# this catches any a failed run left, by the namespace label it gives them.
for kind in gatewayclasses.gateway.networking.k8s.io dataplanes.stunner.l7mp.io; do
  kubectl delete "$kind" -l "stakater.com/test-namespace=$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
done
kubectl delete clusterrolebinding "stunner-gateway-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "stunner-gateway-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
