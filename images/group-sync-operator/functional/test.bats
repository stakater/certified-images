#!/usr/bin/env bats
# Functional test for the group sync operator (ADR-010), in bats (story T.2,
# SA-9844).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the operator up in the namespace, with the GroupSync
# CRD and OpenShift's Group CRD installed.
#
# Proves the operator does its job, which is to copy the groups of an identity
# provider, with their members, into OpenShift Group resources and keep them in
# step. The provider is a Keycloak (KEYCLOAK_IMAGE in tools.env, upstream's own
# image, in development mode) in this namespace, with a realm holding two
# groups: admins (alice, bob) and viewers (carol).
#   - given a GroupSync for that realm, it creates a Group for each, with the
#     same members, marked as synced by this GroupSync from this Keycloak;
#   - on its schedule (every minute) it follows changes made in Keycloak: a
#     member added to admins is added to its Group, and the Group of viewers,
#     deleted in Keycloak, is pruned;
#   - when the GroupSync is deleted, its Groups stay but are no longer marked
#     as its own (upstream's finalizer "disowns" them).
# Control: Keycloak has both groups, and no Group exists, before the GroupSync.
#
# Every name carries a suffix unique to this run (the realm, the Groups, which
# are cluster-scoped, the GroupSync and its Secret), so it can run again in the
# same namespace (scripts/smoke-test.sh does, T.2, SA-9845). teardown_file
# removes them. The administrator's name and password are made up for this
# test.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ADMIN=functional-admin
  export PASSWORD=functional-only-password
  RUN=$(date +%s)$RANDOM
  export RUN
  export REALM=gso-$RUN GROUPSYNC=gso-$RUN SECRET=gso-keycloak-$RUN
  export ADMINS=gso-$RUN-admins VIEWERS=gso-$RUN-viewers
  local image=${KEYCLOAK_IMAGE:?KEYCLOAK_IMAGE must be set (tools.env): the Keycloak the operator syncs from}
  local uid=${TEST_RUN_AS_USER:-}

  # The identity provider: one pod and a Service, under restricted pod
  # security. It is a fixture, not the image under test, and it writes into its
  # own directory at start-up, so its root filesystem is left writable. A
  # second run finds it already there.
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
                 { name: "KC_BOOTSTRAP_ADMIN_PASSWORD", value: $password } ],
          ports: [ { containerPort: 8080 } ],
          securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/realms/master", port: 8080 }, periodSeconds: 5, failureThreshold: 60 }
        } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "keycloak" },
      spec: { selector: { "stakater.com/functional": "keycloak" }, ports: [ { port: 8080 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready pod/keycloak --timeout="$((TIMEOUT * 4))s" >/dev/null 2>&1 || {
    echo "the Keycloak server the operator syncs from did not start within $((TIMEOUT * 4))s" >&2
    kubectl -n "$NS" logs keycloak --tail=20 >&2 || true
    return 1
  }

  # This run's realm, users and groups, made with Keycloak's own admin CLI.
  kc config credentials --server http://localhost:8080 --realm master --user "$ADMIN" --password "$PASSWORD" >/dev/null
  kc create realms -s realm="$REALM" -s enabled=true >/dev/null
  local user group
  for user in alice bob carol; do
    kc create users -r "$REALM" -s username="$user" -s enabled=true -i >"$BATS_FILE_TMPDIR/user-$user"
  done
  for group in admins viewers; do
    kc create groups -r "$REALM" -s name="gso-$RUN-$group" -i >"$BATS_FILE_TMPDIR/group-$group"
  done
  join alice admins
  join bob admins
  join carol viewers
}

teardown_file() {
  # A working operator removes its finalizer when the GroupSync is deleted;
  # if it did not, take it off, so the namespace can go.
  kubectl -n "$NS" delete groupsyncs.redhatcop.redhat.io "$GROUPSYNC" --ignore-not-found --timeout=30s >/dev/null 2>&1 ||
    kubectl -n "$NS" patch groupsyncs.redhatcop.redhat.io "$GROUPSYNC" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  kubectl delete groups.user.openshift.io "$ADMINS" "$VIEWERS" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete secret "$SECRET" --ignore-not-found >/dev/null 2>&1 || true
  kc delete "realms/$REALM" >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# kc <arguments>: Keycloak's admin CLI, run in the Keycloak pod.
kc() { kubectl -n "$NS" exec keycloak -- /opt/keycloak/bin/kcadm.sh "$@" --config /tmp/kcadm.config; }
# join <user> <group>: make a user a member of a group, in Keycloak.
join() {
  local u g
  u=$(cat "$BATS_FILE_TMPDIR/user-$1") g=$(cat "$BATS_FILE_TMPDIR/group-$2")
  kc update "users/$u/groups/$g" -r "$REALM" -s realm="$REALM" -s userId="$u" -s groupId="$g" -n
}
# members <Group>: its users, sorted, comma-separated; fails if there is no such Group.
members() { kubectl get groups.user.openshift.io "$1" -o json 2>/dev/null | jq -er '.users // [] | sort | join(",")'; }
has_members() { [ "$(members "$1")" = "$2" ]; }
no_group() { kubectl get groups.user.openshift.io "$1" 2>&1 | grep -q NotFound; }
synced() { has_members "$ADMINS" alice,bob && has_members "$VIEWERS" carol; }
followed() { has_members "$ADMINS" alice,bob,carol && no_group "$VIEWERS"; }
label() { kubectl get groups.user.openshift.io "$1" -o json | jq -r --arg k "$2" '.metadata.labels[$k] // ""'; }
annotation() { kubectl get groups.user.openshift.io "$1" -o json | jq -r --arg k "$2" '.metadata.annotations[$k] // ""'; }
show() { # what the operator did, for a failure message
  kubectl get groups.user.openshift.io "$ADMINS" "$VIEWERS" -o json 2>/dev/null | jq -r '.items[] | "  Group \(.metadata.name): \(.users)"' >&2 || true
  kubectl -n "$NS" get groupsyncs.redhatcop.redhat.io "$GROUPSYNC" -o json 2>/dev/null |
    jq -r '.status.conditions[]? | "  GroupSync \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs group-sync-operator --tail=15 >&2 || true
}

@test "control: Keycloak has this run's two groups, and no Group exists for them before the GroupSync" {
  run kc get groups -r "$REALM" --fields name --format csv --noquotes
  assert_success
  assert_line "$ADMINS"
  assert_line "$VIEWERS"
  run no_group "$ADMINS"
  assert_success
  run no_group "$VIEWERS"
  assert_success
}

@test "the operator synced Keycloak's groups into Groups, with their members, marked as its own" {
  jq -n --arg ns "$NS" --arg name "$GROUPSYNC" --arg secret "$SECRET" --arg realm "$REALM" \
    --arg admin "$ADMIN" --arg password "$PASSWORD" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: $secret, namespace: $ns },
      stringData: { username: $admin, password: $password } },
    { apiVersion: "redhatcop.redhat.io/v1alpha1", kind: "GroupSync", metadata: { name: $name, namespace: $ns },
      spec: {
        schedule: "* * * * *",
        providers: [ { name: "keycloak", keycloak: {
          realm: $realm, url: ("http://keycloak." + $ns + ".svc:8080"), prune: true,
          credentialsSecret: { name: $secret, namespace: $ns, kind: "Secret" } } } ]
      } }
  ] }' | kubectl apply -f - >/dev/null

  eventually "$TIMEOUT" synced || {
    show
    fail "within ${TIMEOUT}s, expected Group $ADMINS with alice,bob and Group $VIEWERS with carol"
  }
  run label "$ADMINS" group-sync-operator.redhat-cop.io/sync-provider
  assert_output "${GROUPSYNC}_keycloak"
  run annotation "$ADMINS" group-sync-operator.redhat-cop.io/sync.source.host
  assert_output "keycloak.$NS.svc:8080"
}

@test "on its schedule it followed Keycloak: a member added to admins, the deleted viewers group pruned" {
  join carol admins
  kc delete "groups/$(cat "$BATS_FILE_TMPDIR/group-viewers")" -r "$REALM"
  # The schedule is every minute; allow two.
  eventually "$((TIMEOUT * 2))" followed || {
    show
    fail "within $((TIMEOUT * 2))s, expected Group $ADMINS with alice,bob,carol and no Group $VIEWERS"
  }
}

@test "deleting the GroupSync left its Group in place, no longer marked as its own" {
  kubectl -n "$NS" delete groupsyncs.redhatcop.redhat.io "$GROUPSYNC" --timeout="${TIMEOUT}s" >/dev/null
  run has_members "$ADMINS" alice,bob,carol
  assert_success
  run label "$ADMINS" group-sync-operator.redhat-cop.io/sync-provider
  assert_output ""
}
