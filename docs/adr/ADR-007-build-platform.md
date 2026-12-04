# ADR-007: Build platform: GitHub Actions, with Konflux re-evaluated on triggers

- **Status:** Proposed revision 4, 2026-12-04 (the self-hosted runner's scope: a dedicated cluster with a scoped ClusterRole, not one namespace). Revision 3 (accepted 2026-11-30), v2 and v1 are in `archive/`.
- **References:** Konflux (Tekton, Tekton Chains, Hermeto, Conforma, Quay); Red Hat Trusted Software Factory; GitHub, "Using artifact attestations and reusable workflows to achieve SLSA v1 Build Level 3" (see `docs/references.md` §3)

## Context
We need certified OpenCost quickly, and no platform work should block it. Longer term we want strong provenance and policy-gated releases. Red Hat uses Konflux for this, and running Konflux on Stakater Cloud would support our sovereign supply-chain pitch. It would also be a platform we have to operate.

v1 of this ADR said GitHub Actions reaches SLSA Build L2 at best and made "a customer asks for L3" a trigger to migrate. That was wrong: GitHub documents a route to Build L3 using artifact attestations generated inside a reusable workflow (checked 2026-11-25). ADR-006 already makes the pipeline a reusable workflow.

Revision 2 ruled out self-hosted runners entirely. Story P.2b level 2 needs one: the staged image has to run on a real OpenShift cluster before it is promoted to Red Hat, and the cluster is reachable only from inside. Revision 3 says exactly where a self-hosted runner may be used, and keeps it out of everything the provenance claim rests on.

Revision 4 (2026-12-04): the runner now exists, inside an OpenShift cluster that the owner decided is **dedicated to the factory's tests**. With rights in one fixed namespace only (revision 3), every image whose test makes a cluster-scoped object (a ClusterRole for kube-state-metrics and OpenCost, CRDs for operators) can never pass level 2, and every run shares one namespace. Revision 4 gives the runner a fresh project per run and a ClusterRole scoped to what the tests make, and uses the same runner for the daily re-test of published releases.

## Decision
- **Build on GitHub Actions** (`.github/workflows/build-certify.yaml`, a reusable workflow per ADR-006). Keep the steps Konflux-shaped so a later move is a re-host, not a redesign:
  - Hermeto prefetch (ADR-003);
  - offline build;
  - SBOM;
  - CVE gate;
  - preflight;
  - push;
  - cosign sign + attest (ADR-008).
- **One self-hosted runner, for running published digests on its cluster.** A runner (label `openshift-smoke`) inside an OpenShift cluster dedicated to the factory's tests (owner, 2026-12-04; first run 2026-12-04) runs three jobs and nothing else: the `openshift` job of `build-certify.yaml` (level 2, gating promotion to Red Hat), the `openshift` job of `retest.yaml` (the newest published release of every image, daily) and `openshift-janitor.yaml` (nightly sweep). Each runs an already pushed digest and reports the result. None builds, pushes, signs or attests; none holds a secret or more than a read token; none is part of the provenance claim. Build, staging, signing, the Red Hat steps and the issues stay on GitHub-hosted runners. None is reachable from a pull request: no such workflow has a pull-request trigger, and each job's `if:` refuses pull-request events, because `build-certify.yaml` is also called on pull requests. All share one concurrency group, `openshift-smoke`. `tests/run.sh` checks every one of these properties. Design: `docs/planning/p2b-level2-openshift.md`.
- **The runner's rights: a scoped ClusterRole, no cluster-admin** (`deploy/openshift-runner/rbac.yaml`, applied by the cluster's owners). Each run requests a fresh project (OpenShift's ProjectRequest), so the runner is admin of the projects it made and of no other namespace. Cluster-wide it may create and delete ClusterRoles, ClusterRoleBindings and CRDs, hold the reads the tests' ClusterRoles grant (RBAC lets it grant only what it holds), list the cluster-scoped kinds a test could leave behind, read the platform, and `use` the `restricted-v2` SCC. It has no wildcard, no `escalate`, `bind` or `impersonate`, no right over secrets, webhooks or pods outside its projects. A test that needs more (Crossplane, cert-manager, cloudnative-pg's webhooks) does not pass level 2 until a later revision decides; it fails, loudly.
- **The cluster is left as each run found it.** Each run sweeps what earlier runs left, lists every cluster-scoped object it may list before and after, and fails if anything new remains that `scripts/leftovers-allowed.txt` does not name with a reason. A nightly janitor sweeps too.
- **Provenance claim.** We state the level we have checked, and no higher. Until we have assessed our setup against the SLSA v1 Build L3 requirements and recorded the result, the claim is L2.
- **Konflux is re-evaluated, not scheduled.** When any trigger below fires, we write a new ADR that decides whether to move. A trigger does not commit us to migrate.
  - ≥ 10 admitted images; **or**
  - a customer or tender requires something GitHub Actions cannot give: a build platform we host ourselves, or Conforma-style policy gates on release; **or**
  - the first SCO xpkg family is admitted.
- **Portability test**, to be kept true now: `image.yaml` and Containerfiles contain nothing GitHub-specific. Only CI definitions would move.

## Consequences
- \+ No platform work blocks the OpenCost pilot.
- \+ The strongest reason to run Konflux is now sovereignty and policy gating, not a SLSA level. That is a business decision, which is why it gets its own ADR when a trigger fires.
- − A self-hosted runner is not a sandbox for the code it runs. What protects this one: its cluster holds no other workload; it runs only code merged to `main` (publish, the daily re-test, the janitor) or a branch a maintainer dispatches by hand, never a pull request's (checked by `tests/run.sh`); and the repository requires approval before a workflow from an outside contributor's pull request runs (checked 2026-11-30). ⚠️ That last one is a repository setting, not something this repository's files enforce.
- − **Risk (revision 4): the runner's identity reaches across the cluster.** Whoever controls a job on it can read pods, ConfigMaps and workloads in every namespace, label any namespace, and create or delete ClusterRoles, bindings and CRDs, though only with rights it holds itself. On a cluster that runs nothing else, that exposes the cluster's own configuration (not its secrets) and the tests' objects. Accepted by the owner on 2026-12-04 in exchange for testing images that need cluster-scoped objects. Mitigations: least privilege, checked in `tests/run.sh`; no secret on the runner; the owner rebuilds the cluster periodically.
- − A hosted GitHub runner is not a build platform we control. Customers who need that are not served until Konflux or an equivalent.

## Not doing
- Building our own Tekton pipelines from scratch: Konflux already packages them.
- Self-hosted GitHub runners for building, pushing, signing or attesting. They weaken the isolation the provenance claim rests on.
- cluster-admin, or `escalate`/`bind`, for the test runner. Either makes every test identity an admin of the cluster.
