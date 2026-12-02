#!/usr/bin/env bash
# Functional test for the kcp operator (ADR-010).
# Run by scripts/smoke-test.sh once smoke/deploy.sh has the operator, an etcd
# and cert-manager up in the namespace.
#
# Proves the operator does its job, which is to turn a RootShard resource into
# a running kcp:
#   - given a RootShard, it has cert-manager issue kcp's certificates, deploys
#     kcp from the image the RootShard names (our own build, KCP_IMAGE in
#     tools.env) against the etcd in the namespace, and reports the RootShard
#     Running once kcp is ready;
#   - when the RootShard is deleted, kcp's deployment goes with it.
#   The deployment must descend from the RootShard, through the
#   CompiledRootShard the operator writes in between.
# Control: no kcp deployment exists before the RootShard does.
#
# The kcp pods the operator creates do not meet restricted pod security: it
# does not set runAsNonRoot, and a RootShard cannot pass it in (its pod
# template allows node selection, tolerations, host aliases and pull secrets
# only). So the RootShard and kcp run in a second namespace that enforces
# "baseline" and warns on "restricted". The operator under test stays in the
# restricted namespace. The test also records exactly what restricted pod
# security refuses in kcp's pod, as evidence for the finding in image.yaml.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
KCP=${KCP_IMAGE:?KCP_IMAGE must be set (tools.env): the kcp the operator is asked to deploy}
KNS="$NS-kcp"

kubectl create namespace "$KNS" >/dev/null 2>&1 || true
kubectl label namespace "$KNS" --overwrite pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/warn=restricted >/dev/null

# Since v0.10 the operator works in two steps: the RootShard controller writes
# a CompiledRootShard of the same name (owned by the RootShard), and the
# CompiledRootShard controller makes the deployment (owned by that). The test
# follows the chain, so a deployment counts only if it descends from "root".
compiled_root() { # the CompiledRootShard "root", if the RootShard "root" owns it
  kubectl -n "$KNS" get compiledrootshards.deploy.operator.kcp.io root -o json 2>/dev/null |
    jq -r 'select(any(.metadata.ownerReferences[]?; .kind == "RootShard" and .name == "root")) | .metadata.name'
}
kcp_deployments() { # names of the deployments the RootShard owns, through its CompiledRootShard
  [ -n "$(compiled_root)" ] || return 0
  kubectl -n "$KNS" get deployments -o json |
    jq -r '.items[] | select(any(.metadata.ownerReferences[]?; .kind == "CompiledRootShard" and .name == "root")) | .metadata.name'
}

if [ -n "$(kcp_deployments)" ]; then
  echo "FAIL - control: a kcp deployment exists before the RootShard was created" >&2
  exit 1
fi
echo "ok   - control: no kcp deployment before the RootShard"

repository=${KCP%%:*}
tag=${KCP#*:}
jq -n --arg ns "$KNS" --arg etcd "$NS" --arg repository "$repository" --arg tag "$tag" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "cert-manager.io/v1", kind: "Issuer", metadata: { name: "selfsigned", namespace: $ns },
    spec: { selfSigned: {} } },
  { apiVersion: "operator.kcp.io/v1alpha1", kind: "RootShard", metadata: { name: "root", namespace: $ns },
    spec: {
      external: { hostname: ("kcp." + $ns + ".svc.cluster.local"), port: 6443 },
      shardBaseURL: ("https://root-shard-kcp." + $ns + ".svc.cluster.local:6443"),
      certificates: { issuerRef: { group: "cert-manager.io", kind: "Issuer", name: "selfsigned" } },
      cache: { embedded: { enabled: true } },
      etcd: { endpoints: [ ("http://etcd." + $etcd + ".svc.cluster.local:2379") ] },
      image: { repository: $repository, tag: $tag }
    } }
] }' | kubectl apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 4))
phase=""
while :; do
  phase=$(kubectl -n "$KNS" get rootshards.operator.kcp.io root -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$phase" = "Running" ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - the RootShard is '${phase:-without a phase}' after $((TIMEOUT * 4))s, expected Running" >&2
    kubectl -n "$KNS" get rootshards.operator.kcp.io root -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$KNS" get pods >&2 || true
    kubectl -n "$NS" logs kcp-operator --tail=15 >&2 || true
    exit 1
  fi
  sleep 5
done

deployment=$(kcp_deployments | head -n 1)
[ -n "$deployment" ] || {
  echo "FAIL - the RootShard is Running but owns no deployment (CompiledRootShard: '$(compiled_root)')" >&2
  kubectl -n "$KNS" get compiledrootshards.deploy.operator.kcp.io,deployments -o wide >&2 || true
  exit 1
}
image=$(kubectl -n "$KNS" get deployment "$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')
if [ "$image" != "$KCP" ]; then
  echo "FAIL - kcp runs '$image', not the image the RootShard named ($KCP)" >&2
  exit 1
fi
available=$(kubectl -n "$KNS" get deployment "$deployment" -o jsonpath='{.status.availableReplicas}')
if [ "${available:-0}" -lt 1 ]; then
  echo "FAIL - kcp's deployment $deployment has no available replica" >&2
  exit 1
fi
certs=$(kubectl -n "$KNS" get certificates.cert-manager.io -o json | jq '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length')
echo "ok   - the RootShard is Running: kcp runs our image in $deployment ($available ready), with $certs certificate(s) issued by cert-manager"

# Evidence for the finding: ask the API server, without creating anything,
# whether kcp's pod would be admitted into the restricted namespace.
refusal=$(kubectl -n "$KNS" get deployment "$deployment" -o json |
  jq --arg ns "$NS" '{ apiVersion: "v1", kind: "Pod", metadata: { name: "kcp-restricted-check", namespace: $ns }, spec: .spec.template.spec }' |
  kubectl create --dry-run=server -f - 2>&1 >/dev/null || true)
if [ -n "$refusal" ]; then
  echo "note - restricted pod security refuses kcp's pod as the operator makes it: $(printf '%s' "$refusal" | grep -o 'PodSecurity.*' | head -n 1 | cut -c1-200)"
else
  echo "note - restricted pod security now admits kcp's pod as the operator makes it; the finding in image.yaml may be out of date"
fi

kubectl -n "$KNS" delete rootshards.operator.kcp.io root --timeout="$((TIMEOUT * 2))s" >/dev/null
deadline=$(($(date +%s) + TIMEOUT))
while [ -n "$(kcp_deployments)" ] || kubectl -n "$KNS" get deployment "$deployment" >/dev/null 2>&1; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - kcp's deployment is still there ${TIMEOUT}s after its RootShard was deleted" >&2
    exit 1
  fi
  sleep 3
done
echo "ok   - deleting the RootShard removed kcp's deployment"
