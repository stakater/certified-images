#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# the chart's cluster roles, their bindings and the webhook configurations.
# Shared by the three cert-manager images. cert-manager's CRDs are left in
# place: on the throwaway cluster used for pull requests they go with the
# cluster, and deleting CRDs on a shared cluster is not something a test does.
set -uo pipefail

kubectl delete validatingwebhookconfigurations,mutatingwebhookconfigurations,clusterroles,clusterrolebindings \
  -l app.kubernetes.io/instance=cert-manager --ignore-not-found --wait=false >/dev/null 2>&1 || true
