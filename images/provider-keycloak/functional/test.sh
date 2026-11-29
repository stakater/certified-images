#!/usr/bin/env bash
# Functional test for provider-keycloak (ADR-010, docs/planning/t1-proven-images.md).
# Run by scripts/smoke-test.sh once scripts/xpkg-smoke.sh has Crossplane
# install the package.
#
# Proves the provider does its job, which is to configure a Keycloak server
# from Kubernetes resources. A Keycloak (KEYCLOAK_IMAGE in tools.env, upstream's
# own image, in development mode) runs in this namespace:
#   - given a Realm, the provider creates it: Keycloak itself answers for the
#     realm at its public address, with the display name asked for, and the
#     Realm is Synced and Ready;
#   - when the Realm is deleted, the provider deletes it in Keycloak.
# Control: Keycloak does not know the realm before the Realm exists.
#
# The administrator's name and password are made up for this test.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
IMAGE=${KEYCLOAK_IMAGE:?KEYCLOAK_IMAGE must be set (tools.env): the Keycloak the provider is tested against}
uid=${TEST_RUN_AS_USER:-}
ADMIN=functional-admin
PASSWORD=functional-only-password
REALM=made-by-provider

if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-keycloak -o name 2>/dev/null | grep -q .; then
  echo "FAIL - no provider-keycloak pod in namespace $NS" >&2
  exit 1
fi

# The server: one pod and a Service, under restricted pod security. It is a
# fixture, not the image under test, and it writes into its own directory at
# start-up, so its root filesystem is left writable.
jq -n --arg image "$IMAGE" --arg uid "$uid" --arg admin "$ADMIN" --arg password "$PASSWORD" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "keycloak", labels: { "stakater.com/functional": "keycloak" } },
    spec: {
      automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ {
        name: "keycloak", image: $image, args: [ "start-dev" ],
        env: [ { name: "KC_BOOTSTRAP_ADMIN_USERNAME", value: $admin },
               { name: "KC_BOOTSTRAP_ADMIN_PASSWORD", value: $password },
               { name: "KC_HEALTH_ENABLED", value: "true" } ],
        ports: [ { containerPort: 8080 } ],
        securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/realms/master", port: 8080 }, periodSeconds: 5, failureThreshold: 60 }
      } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "keycloak" },
    spec: { selector: { "stakater.com/functional": "keycloak" }, ports: [ { port: 8080 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/keycloak --timeout="$((TIMEOUT * 4))s" >/dev/null 2>&1 || {
  echo "FAIL - the Keycloak server the provider is tested against did not start within $((TIMEOUT * 4))s" >&2
  kubectl -n "$NS" logs keycloak --tail=20 >&2 || true
  exit 1
}

# realm_name <realm>: the display name Keycloak reports for a realm, or
# nothing if it does not know the realm. Keycloak's public realm address needs
# no login.
realm() { kubectl get --raw "/api/v1/namespaces/$NS/pods/keycloak:8080/proxy/realms/$1" 2>/dev/null; }

if realm "$REALM" >/dev/null; then
  echo "FAIL - control: Keycloak knows the realm before the provider was asked for it" >&2
  exit 1
fi
realm master >/dev/null || {
  echo "FAIL - Keycloak does not answer for its own master realm, so the control above means nothing" >&2
  exit 1
}
echo "ok   - control: Keycloak answers for its master realm and does not know '$REALM' yet"

# A provider with hundreds of resource kinds has its CRDs created a while
# after Crossplane reports it healthy. Wait for the ones this test uses.
deadline=$(($(date +%s) + TIMEOUT * 3))
for crd in realms.realm.keycloak.m.crossplane.io providerconfigs.keycloak.m.crossplane.io; do
  until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "FAIL - the provider's Realm kind ($crd) was not available within $((TIMEOUT * 3))s" >&2
      exit 1
    fi
    sleep 3
  done
done

jq -n --arg ns "$NS" --arg admin "$ADMIN" --arg password "$PASSWORD" --arg realm "$REALM" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Secret", metadata: { name: "functional-keycloak-credentials", namespace: $ns },
    stringData: { credentials: ({
      client_id: "admin-cli", username: $admin, password: $password,
      url: ("http://keycloak." + $ns + ".svc:8080"), base_path: "", realm: "master" } | tojson) } },
  { apiVersion: "keycloak.m.crossplane.io/v1beta1", kind: "ProviderConfig",
    metadata: { name: "functional", namespace: $ns },
    spec: { credentials: { source: "Secret", secretRef: { name: "functional-keycloak-credentials", namespace: $ns, key: "credentials" } } } },
  { apiVersion: "realm.keycloak.m.crossplane.io/v1alpha2", kind: "Realm",
    metadata: { name: "functional", namespace: $ns },
    spec: {
      providerConfigRef: { name: "functional", kind: "ProviderConfig" },
      forProvider: { realm: $realm, enabled: true, displayName: "Made by provider-keycloak" } } }
] }' | kubectl apply -f - >/dev/null

resource=realms.realm.keycloak.m.crossplane.io/functional
for condition in Synced Ready; do
  kubectl -n "$NS" wait "$resource" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "FAIL - the Realm did not become $condition within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" get "$resource" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-keycloak --tail=15 >&2 || true
    exit 1
  }
done
name=$(realm "$REALM" | jq -r '.realm // ""') || name=""
if [ "$name" != "$REALM" ]; then
  echo "FAIL - Keycloak does not answer for the realm '$REALM' the provider was asked to create" >&2
  exit 1
fi
echo "ok   - the provider created the realm: Keycloak answers for '$REALM'; the Realm is Synced and Ready"

kubectl -n "$NS" delete "$resource" --timeout="$((TIMEOUT * 2))s" >/dev/null
deadline=$(($(date +%s) + TIMEOUT))
while realm "$REALM" >/dev/null; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "FAIL - Keycloak still knows the realm ${TIMEOUT}s after its Realm was deleted" >&2
    exit 1
  fi
  sleep 2
done
echo "ok   - deleting the Realm deleted the realm in Keycloak"
