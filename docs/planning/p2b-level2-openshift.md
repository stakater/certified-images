# P.2b level 2 — the staged image runs on OpenShift before it is promoted

Story: `docs/roadmap.md` P.2b (👍 Approved 2026-11-26; level 1 done). Driver:
the roadmap's open question for level 2, "which OpenShift cluster, and who
provides its credentials", answered on 2026-11-27: a self-hosted GitHub runner
for this repository, testing in one fixed namespace with least privilege.

**Which cluster (2026-11-30):** an OpenShift cluster that exists only for the
self-hosted runners of Stakater's public repositories. Nothing else runs on
it. ⚠️ It is not set up yet. The runner gets its own service account with
rights in one namespace only, as designed below.

## Why (one paragraph)

Level 1 runs the smoke test on kind with Kubernetes' `restricted` pod security,
which approximates OpenShift and is not OpenShift. Nothing yet proves that an
image is admitted under OpenShift's `restricted-v2` SCC, with a UID the cluster
assigns, before we ask Red Hat to certify it. Level 2 runs the same smoke test
and functional test on a real OpenShift cluster against the digest just staged
to GHCR, and promotion to Red Hat does not run unless it passes.

## Governing constraints

- **ADR-007:** the build stays on GitHub-hosted runners. ADR-007 rev 2 lists
  self-hosted runners under "Not doing" because they weaken the isolation the
  provenance claim rests on. Level 2 needs one, so ADR-007 is revised (rev 3)
  to say exactly where a self-hosted runner may be used: running an already
  staged digest on a cluster. It never builds, pushes, signs or attests, holds
  no publishing credential, and is not part of the provenance claim.
- **ADR-007, one step one script:** level 2 is `scripts/smoke-openshift.sh`,
  which runs `scripts/smoke-test.sh`, the same script level 1 runs. It runs the
  same way from a laptop with a kubeconfig.
- **ADR-002 rule 6:** pull requests hold no credentials. Level 2 runs only in
  publishing runs (merges to `main`, or `publish` run by hand), never on a pull
  request.
- **Invariant 3:** kubectl, which the runner lacks, comes from a pinned image in
  `tools.env` (`KUBECTL_IMAGE`). Level 1 keeps the machine's kubectl, as its
  plan recorded.
- **Invariant 4:** the cluster runs the staged image by digest.
- **Invariant 8:** "passes on OpenShift" is claimed only for images level 2 has
  run; level 1 still says "approximation".

## Prior art

- OpenShift SCC admission, which records the SCC that admitted a pod in its
  `openshift.io/scc` annotation (OpenShift docs, "Managing security context
  constraints"). The test asserts it is `restricted-v2`.
- Kubernetes downward API (`fieldRef: metadata.namespace`) and `$(VAR)`
  expansion in container arguments, so an image can be told its namespace.
- Reloader's own Helm chart in scoped mode (`watchGlobally: false`): a
  namespaced Role with the rules in `reloader-namespaced-rules`, and the
  `--namespaces` flag ("creates no ClusterRole"), at the pinned commit
  `5f3fdbd`. The Reloader smoke fixture copies it.
- Konflux's integration tests run the built image on a cluster before release;
  that is the shape copied (`docs/references.md` §3). Konflux uses ephemeral
  clusters; we use a fixed namespace on a long-lived cluster. That difference is
  ours and is listed as a gap.

## Design

### The cluster (set up by its owners; not in this repository)

| Object | Where | What |
|---|---|---|
| ServiceAccount `hardened-images-runner` | `stakater-actions-runner-controller` (the runner's namespace, confirmed 2026-12-04) | the runner pod's identity, used by nothing else |
| Whatever the runner pod itself needs to run | the runner's namespace | decided by the cluster's owners |
| Namespace `certified-images-smoke` | cluster | labels `pod-security.kubernetes.io/enforce: restricted`, `enforce-version: latest`, `security.openshift.io/scc.podSecurityLabelSync: "false"` |
| RoleBinding → ClusterRole `admin` | `certified-images-smoke` | everything the test does happens here |
| Role + RoleBinding, `get`/`list` on `endpointslices` | `default` | the test reads the API server's addresses there for its no-internet network policy (added 2026-11-30, see below) |
| The runner for this repository | the runner's namespace | uses that service account, with the label `openshift-smoke` |

The runner gets no cluster-scoped permission. It cannot create namespaces,
ClusterRoles or ClusterRoleBindings, so a smoke fixture that needs any of them
fails on OpenShift, loudly, at apply time.

### `scripts/smoke-test.sh`

- **Every pod gets `POD_NAMESPACE`** from the downward API, so `smoke.args` can
  say `$(POD_NAMESPACE)`.
- **`SMOKE_NAMESPACE`**: run in this existing namespace instead of creating
  one. The script then does not create, label or delete the namespace. It
  empties it before and after the test: the extras, by file; workloads, with
  `kubectl delete all --all`; and every ConfigMap except the two the cluster
  manages (`kube-root-ca.crt`, `openshift-service-ca.crt`). RoleBindings it did
  not create, including the runner's own, are left alone.
- **`SMOKE_REQUIRE_SCC`**: after admission, the pod's `openshift.io/scc`
  annotation must equal this value, or the test fails.

### `scripts/smoke-openshift.sh <image-ref> images/<name>` (new)

Level 2. Copies kubectl out of `KUBECTL_IMAGE` into a temporary directory,
then runs `smoke-test.sh` with `SMOKE_NAMESPACE=${SMOKE_NAMESPACE:-certified-images-smoke}`,
`SMOKE_RUN_AS_USER=""` (the cluster assigns the UID) and
`SMOKE_REQUIRE_SCC=restricted-v2`. Credentials are whatever kubectl finds: the
runner pod's service account inside the cluster, a kubeconfig on a laptop.
`make smoke-openshift REF=<ref> IMAGE_DIR=images/<name>`.

### `.github/workflows/build-certify.yaml`: one job becomes three

The roadmap backlog line "split the pipeline into build-and-stage,
test-on-OpenShift, promote-to-Red-Hat" is done here.

1. **`build`** (GitHub-hosted, unchanged steps): build, test, level 1, scan,
   preflight, rehearsal, and with `publish` stage to GHCR, sign and attest. New
   outputs: `redhat`, `ref`, `tag`, `component_id`, `repository`,
   `staging_repository`, `staging_visibility`.
2. **`openshift`** (`runs-on: [self-hosted, openshift-smoke]`), only when
   `build` decided the image goes to Red Hat: check out, run
   `scripts/smoke-openshift.sh` against the staged digest. Concurrency group
   `openshift-smoke`, never cancelled, because every run shares one namespace.
3. **`redhat`** (GitHub-hosted), needs `build` and `openshift`: the Red Hat
   steps exactly as today, reading the plan from `build`'s outputs and the
   evidence (SBOMs) from `build`'s artifact. Uploads its own evidence as
   `evidence-<name>-redhat`.

"The image that was tested is the image that is pushed" still holds: `build`
tests and pushes in one job; `openshift` and `redhat` work on that pushed
digest only.

Level 2 runs only where it gates promotion. An image without a Partner Connect
component is staged without it.

### What changed on `main` between the plan and the rebase (2026-11-30)

This plan was written on 2026-11-27. `main` then gained 164 commits; the
branch was rebased on 2026-11-30. Three things differ from what the plan
assumed:

- **OpenCost now has a Partner Connect component**, so level 2 runs for it,
  and it will fail: its fixtures create a ClusterRole and its Prometheus asks
  for a fixed UID, neither of which the namespace allows. Until its fixtures
  are namespaced, **every OpenCost publish stops before Red Hat**. ⚠️ Open
  decision for the factory owner: make OpenCost's fixtures namespaced before
  this merges, or accept that OpenCost is not promoted until they are. Not
  decided here, and no opt-out was added: an opt-out is how a gate stops
  being one.
- **The smoke test now applies a no-internet network policy** and reads the
  API server's addresses from the EndpointSlices of `default/kubernetes` to
  allow them. The runner's service account therefore needs to read
  EndpointSlices in `default` (the extra row in the table above). Without it
  level 2 fails with "could not find the address of the Kubernetes API
  server". ⚠️ Not yet shown on OpenShift: that the cluster's network plugin
  enforces the policy for the probe, and that the API server stays reachable
  through it.
- **Images that deploy themselves (`smoke/deploy.sh`) and Crossplane packages**
  exist now. None has a Partner Connect component, so level 2 does not run
  for them. In a fixed namespace they are untested, and what they create
  beyond workloads and ConfigMaps is not removed by `empty_namespace`.

### Reloader's smoke fixture: scoped mode

`images/reloader-operator/image.yaml` gains `args: ["--namespaces=$(POD_NAMESPACE)"]`
under `smoke`, and `smoke/rbac.yaml` becomes the chart's scoped-mode Role and
RoleBinding plus the existing metadata Role. No ClusterRole. Level 1 runs this
too, so both levels test the same thing; the functional test already runs in
the pod's own namespace.

### Not changing

The build, the scan, preflight, signing, attestation, the Red Hat steps
themselves, `publish.yaml`, `images.yaml`, OpenCost's fixtures, `smoke-kind.sh`.

## Checks (red first)

In `tests/run.sh`, no cluster:

- **Rendered manifest:** `POD_NAMESPACE` with `fieldRef` `metadata.namespace`.
- **Fixed namespace** (stub kubectl that logs its arguments): with
  `SMOKE_NAMESPACE=fixed`, nothing creates, labels or deletes a namespace, and
  the pod is applied in `fixed`.
- **SCC:** with `SMOKE_REQUIRE_SCC=restricted-v2`, a pod the stub reports as
  admitted by `anyuid` fails, naming both SCCs; one reported as `restricted-v2`
  passes.
- **smoke-openshift.sh:** sets the three variables (stub `smoke-test.sh`).
- `tools.env` shape: the existing check covers the new `KUBECTL_IMAGE`.
- Static: actionlint on the split workflow, shellcheck on the new script.

On a cluster, run by hand before merging, recorded in the PR:

- Level 1 (`make smoke IMAGE=reloader-operator`) passes in scoped mode, with
  its functional test.
- Level 2 on that cluster against the published Reloader digest passes and
  reports `restricted-v2`, once the cluster change is merged.
- **Negative:** level 2 against a fixture that writes to its root filesystem
  fails.

Not testable before merge: the split workflow on a real publish. Merging
publishes, so the first publishing run is the end-to-end check and the author
watches it.

## Human steps and outward-facing actions

- **Cluster owners:** set up the cluster and the objects in the table above.
- **Factory owner (Rasheed Amir):** review this plan and ADR-007 rev 3; merge.
  Merging changes the publishing pipeline, so the next merge that touches an
  image is its first real run.
- Nothing here adds a repository secret.

## Out of scope

- **OpenCost on OpenShift.** It needs namespace-scoped fixtures, or a
  cluster-scoped grant the owners accept. Its own change when it gets a
  Partner Connect component.
- **Private staged images.** The test namespace has no GHCR pull secret, so a
  private image fails level 2 with an image pull error. Both images are public
  today.
- **Sandboxing the runner.** A self-hosted runner is not a sandbox for code
  it runs. Only publishing runs on `main` use the runner, and only the
  factory team merges to `main` (ADR-002 rule 6), so that is the trust
  boundary.
- An ephemeral cluster per run, as Konflux does.

## Done means

The roadmap's Done line for P.2b: a publishing run deploys the staged digest to
OpenShift under `restricted-v2`, waits for Ready, runs the smoke and functional
tests, cleans up, and promotion to Red Hat does not run unless it passes. Plus:
`make verify` green; ADR-007 rev 3 merged with v2 archived; README status,
CLAUDE.md (testing table and layout), `docs/references.md` and the roadmap
updated; the cluster change merged; a real level 2 run on Reloader recorded.
P.2b moves to ✅ only after the first publishing run passes level 2.

## 2026-12-04: dedicated cluster

Added by the coordinator, who took this story over from #70 (owner's
decision, 2026-12-04; Tehreem's two commits are kept, with her as author, and
she reviews). Everything above is her plan as written; where it differs from
below, below wins.

**What changed.** The runner exists: label `openshift-smoke`, service account
`certified-images-runner`, inside an OpenShift cluster. Run 47308854931
(branch `test/level2-runner-check`) passed `scripts/smoke-openshift.sh` for
Reloader in the fixed namespace under restricted-v2. The owner then decided:

1. **The cluster is dedicated to the factory's tests.** The runner may have a
   ClusterRole scoped to what the tests make, and each run gets a fresh
   namespace. The fixed namespace stays as an option (`SMOKE_NAMESPACE`).
2. The coordinator takes #70 over; it can be closed in favour of the new PR.
3. **Nothing may be left on the cluster** (owner's guarantee, same day).

**Design now.**

- **A fresh project per run** (`SMOKE_PROJECT_REQUEST=1`, set by
  `smoke-openshift.sh`): OpenShift's ProjectRequest, so the runner is admin of
  the projects it made and of no other namespace. Labelled
  `stakater.com/smoke-run=<run>` and for restricted pod security; deleted as a
  project afterwards. Without project requests, cluster-wide pod rights would
  let the runner start a pod with a privileged service account in any
  namespace: that is cluster-admin by another name.
- **The runner's RBAC** is `deploy/openshift-runner/rbac.yaml`, one comment per
  rule naming the test that needs it; `tests/run.sh` rejects a wildcard,
  escalate/bind/impersonate, secrets, more than reading pods across the
  cluster, more than listing webhooks, a binding to cluster-admin/admin/edit,
  and a rule without a reason. A test that needs more (Crossplane and the
  xpkg packages, cert-manager under kcp-operator, cloudnative-pg's webhooks,
  etcd-druid and group-sync-operator's unread upstream rules) fails level 2
  at apply time until the owner decides otherwise.
- **Every pod in the namespace** must be admitted under restricted-v2, not only
  the generic pod: images that deploy themselves are checked too.
- **No leftovers** (`scripts/smoke-test.sh`, `SMOKE_LEFTOVERS=fail` on
  OpenShift):
  - before the run, `scripts/smoke-sweep.sh` deletes what earlier runs left:
    every cluster-scoped object labelled `stakater.com/smoke-run`, and every
    namespace named `smoke-*`;
  - then every cluster-scoped object of every kind the runner may list (from
    its own RBAC, `kubectl auth can-i --list`) is listed by kind and name;
  - before cleanup, whatever appeared is labelled with the run, so a sweep
    finds it if the cleanup is cut short;
  - after cleanup the cluster is listed again, waiting up to 180 s for
    deletions; anything new that `scripts/leftovers-allowed.txt` does not name,
    with a reason, fails the run, by name. This catches what the software
    under test made, not only what carries the label;
  - an identity that can create no cluster-scoped object (the fixed-namespace
    mode with namespace-only rights) cannot leave one, and says so;
  - the runner's own RBAC is never labelled, counted or swept: every
    ClusterRoleBinding whose subjects include the runner (`kubectl auth
    whoami`) and the ClusterRoles they reference (`runner_protected`,
    `scripts/lib.sh`), read again at each listing. On 2026-12-04 the owner
    applied the runner's RBAC during a run; that run labelled it and the next
    run's sweep deleted the runner's ClusterRole. A run or sweep that cannot
    tell who it is fails. OpenShift's mirror kinds (`*.authorization.openshift.io`,
    `projects`) are not listed;
  - on kind (`smoke-kind.sh`) the same listing runs with `SMOKE_LEFTOVERS=report`:
    the cluster is deleted next, so a leftover is a `note -` line that shows
    what would fail on OpenShift.
  - `.github/workflows/openshift-janitor.yaml` sweeps nightly and reports what
    it removed.
  - The guarantee holds only while one job uses the cluster at a time: every
    job on it is in the concurrency group `openshift-smoke`. GitHub cancels a
    *pending* job when a newer one joins the same group; ⚠️ the cluster's
    owners should also run the runner scale set with at most one runner.
  - **Periodic cluster rebuilds** are the owner's operational practice and
    the backstop: what no listing can see (a kind the runner may not list, a
    change to an existing object) goes with the cluster.
- **Level 2 runs today's smoke test**: functional test, its re-run, the
  mutation check, and (in a publishing run, given the previous release) the
  upgrade test.
- **Platform**: `smoke-openshift.sh` writes `platform.json`
  (`scripts/platform-info.sh`, which reads the ClusterVersion), even when the
  test fails, and fails if the cluster is not OpenShift. The record (trigger
  `publish` or `retest`) and the signed test result (attested by the `redhat`
  job onto the staged digest, next to the kind result) say OpenShift and its
  version.
- **Where it runs**: the `openshift` job of `build-certify.yaml` (publish only,
  gates the `redhat` job); a daily `openshift` job in `retest.yaml` (every
  image's newest published release, one after another, recorded with trigger
  `retest`; issues titled "Published <image> fails on OpenShift", kept by a
  GitHub-hosted job); the nightly janitor. Never from a pull request.
- **harden-runner** is not run on this runner, by a tested exemption
  (`docs/hardened-actions.md`).
- **kubectl first** (owner, 2026-12-04): SCO is to replace Red Hat's
  `ose-cli` with `images/kubectl`. Its functional test gained what SCO's charts
  run ose-cli for (get, merge patch and wait; rollout restart and status; exec)
  and, on OpenShift only, listing OLM's InstallPlans and
  ClusterServiceVersions and reading the ClusterVersion where allowed; on kind
  that case is a printed `skip -` line, never a pass (`scripts/bats.sh`).

**Known not to pass level 2 yet** (from reading the tests, 2026-12-04; ⚠️
not run): deploy scripts that set `fsGroup: 0` unconditionally
(etcd-backup-restore, etcd-wrapper, kcp, netbird-management, prometheus,
prometheus-config-reloader); OpenCost's Prometheus fixture with a fixed UID;
the Crossplane chart's fixed UID 65532; and the RBAC cases above. Each is the
image's own change. `client_pod` (scripts/functional-lib.sh) no longer forces
UID 1001 when the cluster assigns one.

**Crossplane and its packages (group D), after run 47338284494.** All eight
failed at `helm is required`: the runner had no helm (now pinned as
`HELM_IMAGE`, #229). Fixed since, from reading: the chart's UID/GID 65532 (helm merged it into our securityContext; null removes
it when the cluster assigns the UID), a digest reference refused by
`images/crossplane/smoke/deploy.sh`, and a cleanup that uninstalled Crossplane
before its packages' finalizers were released and left its CRDs and webhook
configuration (`crossplane_claim` / `crossplane_remove`, `scripts/lib.sh`).
⚠️ Still not run on OpenShift. **They cannot pass under this RBAC by
design**: installing Crossplane creates aggregated ClusterRoles (Kubernetes
requires escalate, or every right, for an `aggregationRule`) and binds
Crossplane's RBAC manager, which holds escalate and bind; its core role holds
secrets and webhook configurations cluster-wide. Whoever installs Crossplane
is therefore cluster-admin in effect, which `tests/run.sh` forbids for this
runner; the cluster also holds other secrets, so no such identity is an
option. What remains: Crossplane pre-installed by the cluster's owners (then
the packages are tested on it, and the crossplane image itself is not tested
here), or group D tested on kind only. The ADR-007 rev 5 pull request (#230)
decides.

**Human steps.** The cluster's owners: set the runner's namespace in
`deploy/openshift-runner/rbac.yaml`, apply it, and keep one runner. The owner:
review ADR-007 rev 4 and ADR-010 rev 4.

## 2026-12-04, later: the cluster is shared, not dedicated

Added after the cluster's operator corrected the premise of the section
above. Where it differs from above, this wins. Decision: ADR-007 rev 5.

**Facts.** The runner is ServiceAccount `hardened-images-runner` in
`stakater-actions-runner-controller` (label `openshift-smoke`; names fixed in
`rbac.yaml` by #226). The cluster also runs other workloads and holds their
secrets (a GitOps key, registry and GitHub tokens). The runner's rights are
`deploy/openshift-runner/rbac.yaml`, a RoleBinding in `default`
(EndpointSlices), and `system:openshift:scc:privileged` in its own namespace
for the runner pod's Docker sidecar. Cluster-admin (#223) was closed: its
premise was false. "Owner's decision 1" above ("dedicated to the factory's
tests") is withdrawn.

**Incident.** The leftover check labelled the runner's own ClusterRole,
applied by hand during a run, as that run's leftover, and the next run's
sweep deleted it (retest runs 47351821504, 47354065756, 47358722721). The
fix to the check is on `fix/openshift-sweep-protects-runner`; rev 5's RBAC
also makes it impossible: the runner may change or delete only four
ClusterRoles and bindings, by name.

**What changed in `rbac.yaml`.** No write on CRDs (read only). ClusterRoles
and bindings: create and read any, update/patch/delete only
`smoke-kube-state-metrics`, `smoke-opencost`, `smoke-kube-rbac-proxy-auth`,
`smoke-kube-rbac-proxy-metrics`, which those three images' `smoke/rbac.yaml`
now use as fixed names. `tests/run.sh` rejects the removed rights. Kept, with
the residual risk named in ADR-007 rev 5: patch on every namespace, reads of
pods and ConfigMaps cluster-wide, and the privileged SCC (every job uses
Docker only to fetch kubectl, yq, bats and a digest; removing Docker is a
story to write).

**Images that cannot pass level 2 on this cluster** (escalate/bind, webhooks
or CRDs): crossplane, function-auto-ready, function-environment-configs,
function-kcl, provider-helm, provider-keycloak, provider-kubernetes,
provider-vault, kcp-operator, cloudnative-pg, plugin-barman-cloud,
etcd-druid, group-sync-operator, stunner-gateway-operator, traefik. ⚠️ From
reading their tests, not from runs. Recommended to the owner: kind only, and
no OpenShift claim (ADR-010 rev 4), until a dedicated cluster exists (P.2e).

**Human steps.** The cluster's owners: re-apply `rbac.yaml` after this
merges, while the runner is idle (an object that appears during a run is
treated as the run's leftover); pin the runner pod to a node no other
workload uses. The owner: decide on rev 5 and the fifteen images.

**Waivers (same day, owner's request via the coordinator).** The fifteen
images above each got a daily "Published <image> fails on OpenShift" issue.
Each now carries `test.openshiftWaiver` (reason linking issue #237, until
2027-01-03; check-image rule 25 fails after that): the daily OpenShift
re-test prints "not run on OpenShift: <reason>", records no run and opens no
issue. The publish gate is unchanged. Group C (#229) confirmed the secrets
grants in cloudnative-pg's, plugin-barman-cloud's, group-sync-operator's and
kcp-operator's upstream ClusterRoles, and kcp-operator's `kubectl create
namespace`; its namespace-scoped option is weighed in ADR-007 rev 5.

**Owner's decision (2026-12-04, later).** Option (c): kind only for the
waived images until a dedicated cluster exists (P.2e). Fifteen images are
waived: the fourteen above, stunner-gateway-operator included (OpenShift run
47432413224 shows it installing 7 CRDs and 2 APIServices, which rev 5's role
does not allow), plus traefik. traefik is waived for a
different reason: it is vanilla-only by design (SA-9864 option A), and
Traefik v3.8 needs Gateway API v1.7.0, which OpenShift 4.21 does not serve.
Adding or renewing a waiver no longer republishes the image:
`changed-images.sh` ignores an `image.yaml` diff that touches only the
waivers and comments.

**Re-applying the role.** The cluster's owners re-apply `rbac.yaml` only
after the janitor has swept what earlier runs left: once applied, the
narrowed role can no longer delete CRDs.
