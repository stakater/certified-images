#!/usr/bin/env bash
# Remove what smoke/deploy.sh created (scripts/smoke-test.sh runs this last).
# The namespace is deleted by the smoke test itself. Crossplane's own
# cluster-scoped objects (its CRDs, webhook configuration, packages) are
# removed too, while Crossplane still runs to release their finalizers, but
# only if this test's Crossplane installed them (crossplane_claim, lib.sh):
# the OpenShift cluster outlives the test.
set -uo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
crossplane_remove "$NS" crossplane-smoke "${TEST_TIMEOUT:-90}"
