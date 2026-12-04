#!/usr/bin/env bash
# Shared by the factory scripts. Source it; do not run it.
#
# Sets ENGINE (docker unless overridden) and loads the pinned tool images from
# tools.env. A variable already set in the environment wins, so a caller can
# override one tool without editing the file.

ENGINE=${ENGINE:-docker}

_lib_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ -f "$_lib_root/tools.env" ] || {
  echo "lib.sh: $_lib_root/tools.env not found" >&2
  exit 1
}
while IFS='=' read -r _key _value; do
  case "$_key" in '' | \#*) continue ;; esac
  [ -n "${!_key:-}" ] || export "$_key=$_value"
done <"$_lib_root/tools.env"
unset _lib_root _key _value

# crane <args...>: run crane from its pinned image, with the registry
# credentials of the current container-engine login if there is one
# (~/.docker/config.json, or the file named by REGISTRY_AUTH_FILE).
# REGISTRY_INSECURE=1 allows a plain-HTTP registry; TOOL_NETWORK joins a
# container network. Both are for the local rehearsal.
crane() {
  local auth mounts=()
  auth=${REGISTRY_AUTH_FILE:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
  [ -f "$auth" ] && mounts=(-v "$auth:/auth/config.json:ro" -e DOCKER_CONFIG=/auth)
  "$ENGINE" run --rm ${TOOL_NETWORK:+--network "$TOOL_NETWORK"} ${mounts[@]+"${mounts[@]}"} \
    "$CRANE_IMAGE" ${REGISTRY_INSECURE:+--insecure} "$@"
}

# pinned_kubectl <dir>: put kubectl from KUBECTL_IMAGE (tools.env) into <dir>,
# for a machine that has none (the OpenShift runner) or whose own is not the
# pinned one.
pinned_kubectl() { pinned_binary "$KUBECTL_IMAGE" /bin/kubectl "$1"; }
# pinned_helm <dir>: the same for helm, from HELM_IMAGE (tools.env).
pinned_helm() { pinned_binary "$HELM_IMAGE" /usr/bin/helm "$1"; }
pinned_binary() { # <image> <path in it> <dir>
  local cid
  cid=$("$ENGINE" create "$1") || return 1
  "$ENGINE" cp "$cid:$2" "$3/$(basename "$2")" >/dev/null || {
    "$ENGINE" rm "$cid" >/dev/null 2>&1
    return 1
  }
  "$ENGINE" rm "$cid" >/dev/null 2>&1 || true
  chmod +x "$3/$(basename "$2")"
}

# cluster_listable_kinds: the cluster-scoped kinds (kubectl api-resources
# names) the current identity may list, one per line, from its own RBAC rules
# (kubectl auth can-i --list). Fails if either cannot be read. Used to list
# the whole cluster before and after a smoke test run (scripts/smoke-test.sh)
# and to sweep what runs left (scripts/smoke-sweep.sh).
cluster_listable_kinds() {
  local rules kinds kind
  rules=$(kubectl auth can-i --list 2>/dev/null) || return 1
  kinds=$(kubectl api-resources --namespaced=false --verbs=list -o name 2>/dev/null) || return 1
  for kind in $kinds; do
    # OpenShift's ProjectRequest is create-only: "list" answers with a Status
    # (may this user request a project?), which kubectl prints as
    # status/<unknown>, and the sweep then fails to delete it (2026-12-04).
    [ "$kind" != projectrequests.project.openshift.io ] || continue
    # OpenShift's authorization.openshift.io kinds and its projects are the
    # same objects as RBAC's and the namespaces, under another name: listed
    # twice, and the sweep fails to delete the alias (2026-12-04).
    case "$kind" in *.authorization.openshift.io | projects.project.openshift.io) continue ;; esac
    awk -v kind="$kind" '
      BEGIN { group = kind; if (!sub(/^[^.]*\./, "", group)) group = "" }
      NR == 1 { next }
      {
        # Resources  Non-Resource URLs  Resource Names  Verbs: the last two
        # are [..] lists; a rule limited to named objects lists no kind.
        n = split($0, part, "[")
        verbs = part[n]; names = part[n - 1]
        if (names !~ /^\][[:space:]]*$/) next
        if (verbs !~ /(^|[[:space:]])(list|\*)[][[:space:]]/) next
        r = $1
        if (r == kind || r == "*" || r == "*.*" || (group != "" && r == "*." group)) { found = 1; exit }
      }
      END { if (found) print kind }
    ' <<<"$rules"
  done
}

# runner_protected: the cluster-scoped objects that are the runner's own and
# that no run may label, count as a leftover or sweep, as `kubectl get -o name`
# prints them: every ClusterRoleBinding whose subjects include this identity
# (kubectl auth whoami), and the ClusterRoles they reference. On 2026-12-04
# the owner applied the runner's RBAC while a run was in progress; that run
# labelled it as its own and the next run's sweep deleted the runner's
# ClusterRole. Fails if it cannot tell who it is or read the bindings.
# shortcut: RoleBindings are not read (the runner cannot list them across
# namespaces); a ClusterRole only a RoleBinding gives it is not protected.
runner_protected() {
  local me crbs
  me=$(kubectl auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null) && [ -n "$me" ] || return 1
  crbs=$(kubectl get clusterrolebindings.rbac.authorization.k8s.io -o json 2>/dev/null) || return 1
  jq -r --arg me "$me" '.items[]
    | select(any(.subjects[]?; (.kind == "User" and .name == $me)
        or (.kind == "ServiceAccount" and "system:serviceaccount:\(.namespace):\(.name)" == $me)))
    | "clusterrolebinding.rbac.authorization.k8s.io/\(.metadata.name)",
      (select(.roleRef.kind == "ClusterRole") | "clusterrole.rbac.authorization.k8s.io/\(.roleRef.name)")' <<<"$crbs"
}
