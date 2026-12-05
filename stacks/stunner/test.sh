#!/usr/bin/env bash
# The STUNner stack, end to end (scripts/stack-test.sh): our operator runs our
# stunnerd for a Gateway, configures it from a UDPRoute, and a TURN client
# relays UDP through it to an echo server.
#
# The operator is deployed the way its own smoke test deploys it, and the
# operator's own functional test runs, with our stunnerd as the Dataplane's
# image instead of upstream's (TEST_STUNNERD_IMAGE). The per-image tests cannot
# show this: the operator's runs upstream's stunnerd, and stunnerd's runs from
# a configuration file, without an operator.
#
# Control (in the functional test): before the UDPRoute, nothing is relayed.
set -euo pipefail

OPERATOR=${TEST_IMAGE_STUNNER_GATEWAY_OPERATOR:?} STUNNERD=${TEST_IMAGE_STUNNERD:?}
ROOT=${TEST_ROOT:?}
NS=stack-stunner

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null
TEST_NAMESPACE=$NS TEST_IMAGE=$OPERATOR TEST_RUN_AS_USER=1000680000 TEST_SOURCE=${TEST_SOURCE_STUNNER_GATEWAY_OPERATOR:?} \
  "$ROOT/images/stunner-gateway-operator/smoke/deploy.sh"

TEST_NAMESPACE=$NS TEST_RUN_AS_USER=1000680000 TEST_STUNNERD_IMAGE=$STUNNERD \
  "$ROOT/images/stunner-gateway-operator/functional/test.sh"
echo "ok   - our operator ran our stunnerd ($STUNNERD) for a Gateway, and media went through it once a UDPRoute allowed it"
