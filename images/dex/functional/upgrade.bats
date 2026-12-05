#!/usr/bin/env bats
# Upgrade test for Dex (story T.2 step 2, ADR-010): the previous published
# release (TEST_PREVIOUS_IMAGE) runs Dex on persistent storage and logs a user
# in with offline access; the Dex pod is then started again from this build
# (TEST_IMAGE) on the same storage. What is carried across lives in storage,
# not in the configuration:
#   - the signing key the previous release generated, which signed its ID
#     token: this build must serve it (a Dex with fresh storage makes a new one);
#   - the refresh token the previous release issued (an offline session and a
#     refresh token in storage): this build must take it and issue a new ID
#     token for the same user.
# Storage: etcd (Red Hat's hardened etcd, ETCD_IMAGE in tools.env, a test
# fixture). This build has no sqlite3 (CGO is off, image.yaml) and the smoke
# configuration's memory storage does not outlive the pod. The etcd pod is not
# restarted; the Dex pods come and go around it, as in a real upgrade.
# Run by scripts/smoke-test.sh after the functional test. Re-runnable: every
# name carries this run's number. The client and user are the smoke
# configuration's (image.yaml); the hash protects nothing.
# Control: a refresh token Dex did not issue is refused.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PREVIOUS=${TEST_PREVIOUS_IMAGE:?TEST_PREVIOUS_IMAGE must be set}
  export NEW=${TEST_IMAGE:?TEST_IMAGE must be set}
  export ETCD=${ETCD_IMAGE:?ETCD_IMAGE must be set (tools.env)}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ISSUER=http://127.0.0.1:5556/dex
  RUN="$(date +%s)$RANDOM"
  export NAME="dex-up-$RUN"
  export CLIENT="$NAME-client"
  export STATE="$BATS_FILE_TMPDIR"
  local uid=${TEST_RUN_AS_USER:-}
  export POD_SECURITY
  POD_SECURITY=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)')
  export CONTAINER_SECURITY='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'
  # The etcd fixture and Dex's configuration. The hash is of the word
  # "password", from Dex's own example configuration.
  jq -n --arg name "$NAME" --arg etcd "$ETCD" --arg ns "$NS" --arg issuer "$ISSUER" \
    --argjson pod "$POD_SECURITY" --argjson sc "$CONTAINER_SECURITY" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod", metadata: { name: ($name + "-etcd"), labels: { "stakater.com/fixture": ($name + "-etcd") } },
      spec: {
        automountServiceAccountToken: false, securityContext: $pod,
        containers: [ {
          name: "etcd", image: $etcd,
          args: [ "--name=etcd", "--data-dir=/var/lib/etcd/data",
                  "--listen-client-urls=http://0.0.0.0:2379",
                  ("--advertise-client-urls=http://" + $name + "-etcd." + $ns + ".svc.cluster.local:2379"),
                  "--listen-peer-urls=http://127.0.0.1:2380" ],
          ports: [ { containerPort: 2379 } ], securityContext: $sc,
          readinessProbe: { httpGet: { path: "/health", port: 2379 }, periodSeconds: 2 },
          volumeMounts: [ { name: "data", mountPath: "/var/lib/etcd" } ]
        } ],
        volumes: [ { name: "data", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: ($name + "-etcd") },
      spec: { selector: { "stakater.com/fixture": ($name + "-etcd") }, ports: [ { port: 2379 } ] } },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: ($name + "-config") },
      data: { "config.yaml": ({
        issuer: $issuer,
        storage: { type: "etcd", config: { endpoints: [ ("http://" + $name + "-etcd:2379") ], namespace: "dex/" } },
        web: { http: "0.0.0.0:5556" }, telemetry: { http: "0.0.0.0:5558" },
        enablePasswordDB: true, oauth2: { passwordConnector: "local" },
        staticClients: [ { id: "functional-client", name: "Functional test", secret: "functional-client-secret",
                           redirectURIs: [ "http://127.0.0.1/callback" ] } ],
        staticPasswords: [ { email: "user@smoke.invalid", hash: "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W",
                             username: "user", userID: "08a8684b-db88-4b73-90a9-3cd1661f5466" } ]
      } | tojson) } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
}

teardown_file() {
  kubectl -n "$NS" delete pod "$NAME" "$NAME-etcd" "$CLIENT" --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete service "$NAME-etcd" configmap "$NAME-config" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# deploy <image> <seconds>: Dex as the smoke test runs it (restricted pod
# security, no route to the internet), on the etcd storage. Dex gives etcd 5s
# at start, then exits. Its first connection can miss that window even after
# etcd answers through its Service from Dex's own pod (the wait below, #171):
# PR #179's run on 2026-12-04 passed the wait and Dex still timed out. So Dex
# may restart (OnFailure), as any Deployment would restart it; the pod must
# still become Ready within <seconds>. An image that does nothing exits 0 and
# never becomes Ready, so the stand-in control still fails.
deploy() {
  local init=${TEST_NO_INTERNET_INIT:-}
  jq -n --arg name "$NAME" --arg image "$1" --argjson pod "$POD_SECURITY" --argjson sc "$CONTAINER_SECURITY" \
    --arg ubi "${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}" \
    --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "OnFailure", automountServiceAccountToken: false, securityContext: $pod,
      initContainers: ($init + [ {
        name: "wait-for-etcd", image: $ubi, securityContext: $sc,
        command: [ "sh", "-c", ("i=0; until curl -sf -m 3 -o /dev/null http://" + $name + "-etcd:2379/health"
          + "; do i=$((i+1)); if [ $i -ge 20 ]; then echo \"etcd does not answer through its Service\"; exit 1; fi; sleep 2; done") ]
      } ]),
      containers: [ {
        name: "app", image: $image, args: [ "dex", "serve", "/etc/dex/config.yaml" ],
        env: [ { name: "DEX_EXPAND_ENV", value: "false" } ],
        ports: [ { containerPort: 5556 }, { containerPort: 5558 } ], securityContext: $sc,
        readinessProbe: { httpGet: { path: "/healthz/ready", port: 5558 }, periodSeconds: 2 },
        volumeMounts: [ { name: "config", mountPath: "/etc/dex", readOnly: true } ]
      } ],
      volumes: [ { name: "config", configMap: { name: ($name + "-config") } } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$NAME" --timeout="$2s" >/dev/null; then
    # Why it is not Ready, so a failure explains itself (#171).
    echo "# pod: $(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.phase} {.status.containerStatuses[0].state}' 2>&1)"
    kubectl -n "$NS" logs "$NAME" --all-containers --prefix --tail=20 2>&1 | sed 's/^/# /'
    return 1
  fi
}
image() { kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.spec.containers[0].image}'; }
token() { # <form fields...>: the token endpoint's answer, asked from the client pod
  local ip args=()
  ip=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.podIP}')
  for f in "$@"; do args+=(--data-urlencode "$f"); done
  kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 10 -u functional-client:functional-client-secret "${args[@]}" "http://$ip:5556/dex/token"
}
claim() { # <JWT> <part 1|2> <field>: a field of a token's header or claims
  local part
  part=$(printf '%s' "$1" | cut -d. -f"$2" | tr '_-' '/+')
  case $((${#part} % 4)) in 2) part="$part==" ;; 3) part="$part=" ;; esac
  part=$(printf '%s' "$part" | base64 -d 2>/dev/null || printf '%s' "$part" | base64 -D 2>/dev/null || true)
  jq -r --arg f "$3" '.[$f] // ""' <<<"$part"
}
kids() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$NAME:5556/proxy/dex/keys" | jq -r '.keys[].kid'; }

@test "the previous release runs Dex on etcd storage" {
  kubectl -n "$NS" wait --for=condition=Ready "pod/$NAME-etcd" --timeout=120s >/dev/null ||
    fail "the etcd fixture did not become ready"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}" ||
    fail "could not start the client pod the requests are made from"
  # The release that is already published gets longer to start than the build
  # under test: when the build is the stand-in, it must be the build that fails.
  run deploy "$PREVIOUS" "$((TIMEOUT > 120 ? TIMEOUT : 120))"
  assert_success
  run image
  assert_output "$PREVIOUS"
}

@test "control: a refresh token Dex did not issue is refused" {
  answer=$(token grant_type=refresh_token refresh_token=not-one-dex-issued) || true
  if jq -e '.id_token' <<<"$answer" >/dev/null 2>&1; then
    fail "control: Dex issued a token for a refresh token it never issued"
  fi
}

@test "the previous release logs the user in with offline access, and stores the session" {
  answer=$(token grant_type=password "scope=openid email offline_access" username=user@smoke.invalid password=password) || true
  jq -r '.refresh_token // ""' <<<"$answer" >"$STATE/refresh"
  jq -r '.id_token // ""' <<<"$answer" >"$STATE/id"
  [ -n "$(cat "$STATE/refresh")" ] ||
    fail "the previous release issued no refresh token. It answered: $(printf '%s' "$answer" | cut -c1-200)"
  claim "$(cat "$STATE/id")" 1 kid >"$STATE/kid"
  [ -n "$(cat "$STATE/kid")" ] || fail "the previous release's ID token names no signing key"
  run kids
  assert_output --partial "$(cat "$STATE/kid")"
}

@test "started again from this build on the same storage, Dex is up" {
  run kubectl -n "$NS" delete pod "$NAME" --wait=true --timeout=120s
  assert_success
  run deploy "$NEW" "$TIMEOUT"
  assert_success
  run image
  assert_output "$NEW"
}

@test "this build serves the signing key the previous release generated" {
  run kids
  assert_success
  assert_output --partial "$(cat "$STATE/kid")"
}

@test "this build takes the previous release's refresh token and issues a new ID token for the user" {
  answer=$(token grant_type=refresh_token "refresh_token=$(cat "$STATE/refresh")") || true
  id=$(jq -r '.id_token // ""' <<<"$answer" 2>/dev/null || true)
  [ -n "$id" ] || fail "this build refused the previous release's refresh token. It answered: $(printf '%s' "$answer" | cut -c1-200)"
  run claim "$id" 2 iss
  assert_output "$ISSUER"
  run claim "$id" 2 email
  assert_output user@smoke.invalid
}
