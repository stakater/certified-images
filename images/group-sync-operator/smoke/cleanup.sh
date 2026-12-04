#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). CRDs are left in place: on the throwaway cluster used for pull
# requests they go with the cluster, and deleting CRDs on a shared cluster is
# not something a test does.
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
