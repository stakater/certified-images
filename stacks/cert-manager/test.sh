#!/usr/bin/env bash
# The cert-manager stack, end to end (scripts/stack-test.sh): our controller,
# our CA injector and our webhook, together, installed by upstream's chart
# the way each image's own smoke test installs it, in a namespace that
# enforces restricted pod security. Each image's smoke test runs it next to
# upstream's builds of the other two; this runs ours with each other.
#
# Then the three functional tests, against our three images:
#   controller: a CA Issuer, on a CA from a self-signed ClusterIssuer, issues
#     a certificate chained to that CA (control: its Secret does not exist
#     before);
#   cainjector: the CA of a certificate is injected into a webhook
#     configuration (control: none while the certificate does not exist);
#   webhook: an invalid Certificate is refused by cert-manager's webhook, with
#     its message (control: a valid one is accepted).
set -euo pipefail

CONTROLLER=${TEST_IMAGE_CERT_MANAGER_CONTROLLER:?} CAINJECTOR=${TEST_IMAGE_CERT_MANAGER_CAINJECTOR:?} WEBHOOK=${TEST_IMAGE_CERT_MANAGER_WEBHOOK:?}
ROOT=${TEST_ROOT:?}
NS=stack-cert-manager

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest >/dev/null
until kubectl -n "$NS" get serviceaccount default >/dev/null 2>&1; do sleep 1; done

TEST_NAMESPACE=$NS TEST_IMAGE=$CONTROLLER TEST_RUN_AS_USER=1000680000 CERT_MANAGER_COMPONENT=controller \
  CERT_MANAGER_CAINJECTOR_IMAGE=$CAINJECTOR CERT_MANAGER_WEBHOOK_IMAGE=$WEBHOOK \
  "$ROOT/images/cert-manager-controller/smoke/deploy.sh"

images=$(kubectl -n "$NS" get deployments -l app.kubernetes.io/instance=cert-manager -o json |
  jq -r '[.items[] | .spec.template.spec.containers[].image] | sort | join(" ")')
want=$(printf '%s\n' "$CONTROLLER" "$CAINJECTOR" "$WEBHOOK" | sort | paste -sd' ' -)
[ "$images" = "$want" ] || {
  echo "FAIL - cert-manager runs '$images', expected our three images" >&2
  exit 1
}
echo "ok   - cert-manager runs our controller, our CA injector and our webhook, and nothing else"

for c in controller cainjector webhook; do
  echo "--- functional test: cert-manager-$c"
  TEST_NAMESPACE=$NS TEST_RUN_AS_USER=1000680000 "$ROOT/images/cert-manager-$c/functional/test.sh"
done
