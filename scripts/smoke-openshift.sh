#!/usr/bin/env bash
# Level 2 smoke test: run scripts/smoke-test.sh on OpenShift.
#   scripts/smoke-openshift.sh <image-ref> images/<name>
#
# Runs a staged image, by digest, in one namespace that the cluster's owners
# created for this test (SMOKE_NAMESPACE, default certified-images-smoke). The
# cluster assigns the UID, and the pod must be admitted under the restricted-v2
# SCC. The namespace is emptied before and after; it is never created or
# deleted here.
#
# kubectl comes from KUBECTL_IMAGE (tools.env). Credentials are whatever it
# finds: the pod's service account on the in-cluster runner, a kubeconfig on a
# laptop. See docs/planning/p2b-level2-openshift.md.
set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

REF=${1:?usage: smoke-openshift.sh <image-ref> images/<name>}
DIR=${2:?usage: smoke-openshift.sh <image-ref> images/<name>}
SMOKE_TEST=${SMOKE_TEST:-$ROOT/scripts/smoke-test.sh}

BIN=$(mktemp -d)
container=""
cleanup() {
  [ -n "$container" ] && "$ENGINE" rm "$container" >/dev/null 2>&1
  rm -rf "$BIN"
}
trap cleanup EXIT

# The binary from the pinned image, not whatever the machine has.
container=$("$ENGINE" create "$KUBECTL_IMAGE")
"$ENGINE" cp "$container:/bin/kubectl" "$BIN/kubectl" >/dev/null
chmod +x "$BIN/kubectl"

PATH="$BIN:$PATH" \
  SMOKE_NAMESPACE="${SMOKE_NAMESPACE:-certified-images-smoke}" \
  SMOKE_RUN_AS_USER="" \
  SMOKE_REQUIRE_SCC=restricted-v2 \
  "$SMOKE_TEST" "$REF" "$DIR"
