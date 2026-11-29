#!/usr/bin/env bash
# Remove what scripts/xpkg-smoke.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CRDs are left in place: on the throwaway cluster used for pull requests they
# go with the cluster, and deleting CRDs on a shared cluster is not something
# a test does.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
NAME=${TEST_NAME:?TEST_NAME must be set}
TYPE=${TEST_PACKAGE_TYPE:?TEST_PACKAGE_TYPE must be set}

kubectl delete "$TYPE.pkg.crossplane.io" "$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete deploymentruntimeconfig.pkg.crossplane.io "xpkg-smoke-$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
helm uninstall xpkg-smoke-crossplane --namespace "$NS" >/dev/null 2>&1 || true
