#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CloudNativePG's own cleanup removes the PostgreSQL clusters, its webhook
# configurations and every ClusterRoleBinding whose subject is in the
# namespace, the plugin's included. CRDs and upstream's ClusterRoles are left
# in place, as the other operator tests do.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
"$(dirname "$0")/../../cloudnative-pg/smoke/cleanup.sh"
helm uninstall pbc-cert-manager --namespace "$NS" >/dev/null 2>&1 || true
