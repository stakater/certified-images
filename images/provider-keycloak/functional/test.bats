#!/usr/bin/env bats
# Functional test for provider-keycloak (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# Proves the provider does its job, which is to configure a Keycloak server
# from Kubernetes resources. A Keycloak (KEYCLOAK_IMAGE in tools.env, upstream's
# own image, in development mode) runs in this namespace:
#   - given a Realm, the provider creates it: Keycloak itself answers for the
#     realm at its public address, and the Realm is Synced and Ready;
#   - when the Realm is deleted, the provider deletes it in Keycloak.
# Control: Keycloak does not know the realm before the Realm exists.
#
# The administrator's name and password are made up for this test.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ADMIN=functional-admin
  export PASSWORD=functional-only-password
  export REALM=made-by-provider
  export RESOURCE=realms.realm.keycloak.m.crossplane.io/functional
  local image=${KEYCLOAK_IMAGE:?KEYCLOAK_IMAGE must be set (tools.env): the Keycloak the provider is tested against}
  local uid=${TEST_RUN_AS_USER:-}

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-keycloak -o name 2>/dev/null | grep -q . || {
    echo "no provider-keycloak pod in namespace $NS" >&2
    return 1
  }

  # The server: one pod and a Service, under restricted pod security. It is a
  # fixture, not the image under test, and it writes into its own directory at
  # start-up, so its root filesystem is left writable.
  jq -n --arg image "$image" --arg uid "$uid" --arg admin "$ADMIN" --arg password "$PASSWORD" '{ apiVersion: "v1", kind: "List", items: [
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
    echo "the Keycloak server the provider is tested against did not start within $((TIMEOUT * 4))s" >&2
    kubectl -n "$NS" logs keycloak --tail=20 >&2 || true
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# realm <realm>: what Keycloak says about a realm at its public address, which
# needs no login; fails if Keycloak does not know the realm.
realm() { kubectl get --raw "/api/v1/namespaces/$NS/pods/keycloak:8080/proxy/realms/$1" 2>/dev/null; }
# realm_name <realm>: the realm's name as Keycloak reports it, or nothing.
realm_name() { realm "$1" | jq -r '.realm // ""'; }
# Keycloak still answers for its master realm, and no longer knows ours.
realm_gone() { realm master >/dev/null && ! realm "$REALM" >/dev/null; }

@test "control: Keycloak answers for its master realm and does not know 'made-by-provider' yet" {
  run realm "$REALM"
  assert_failure
  # Without this, the control above means nothing.
  run realm_name master
  assert_output master
}

@test "the provider created the realm: Keycloak answers for 'made-by-provider'; the Realm is Synced and Ready" {
  # A provider with hundreds of resource kinds has its CRDs created a while
  # after Crossplane reports it healthy. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in realms.realm.keycloak.m.crossplane.io providerconfigs.keycloak.m.crossplane.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] ||
        fail "the provider's Realm kind ($crd) was not available within $((TIMEOUT * 3))s"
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
      spec: { credentialsSecretRef: { name: "functional-keycloak-credentials", key: "credentials" } } },
    { apiVersion: "realm.keycloak.m.crossplane.io/v1alpha2", kind: "Realm",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { realm: $realm, enabled: true, displayName: "Made by provider-keycloak" } } }
  ] }' | kubectl apply -f - >/dev/null

  for condition in Synced Ready; do
    kubectl -n "$NS" wait "$RESOURCE" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      kubectl -n "$NS" get "$RESOURCE" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
      kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-keycloak --tail=15 >&2 || true
      fail "the Realm did not become $condition within $((TIMEOUT * 2))s"
    }
  done
  run realm_name "$REALM"
  assert_output "$REALM"
}

@test "deleting the Realm deleted the realm in Keycloak" {
  kubectl -n "$NS" delete "$RESOURCE" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" realm_gone ||
    fail "Keycloak still knows the realm (or no longer answers for master) ${TIMEOUT}s after its Realm was deleted"
}
