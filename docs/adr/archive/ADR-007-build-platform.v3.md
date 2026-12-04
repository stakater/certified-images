# ADR-007: Build platform: GitHub Actions, with Konflux re-evaluated on triggers

- **Status:** Accepted. Revision 3, 2026-11-30. v1 and v2 are in `archive/`.
- **References:** Konflux (Tekton, Tekton Chains, Hermeto, Conforma, Quay); Red Hat Trusted Software Factory; GitHub, "Using artifact attestations and reusable workflows to achieve SLSA v1 Build Level 3" (see `docs/references.md` §3)

## Context
We need certified OpenCost quickly, and no platform work should block it. Longer term we want strong provenance and policy-gated releases. Red Hat uses Konflux for this, and running Konflux on Stakater Cloud would support our sovereign supply-chain pitch. It would also be a platform we have to operate.

v1 of this ADR said GitHub Actions reaches SLSA Build L2 at best and made "a customer asks for L3" a trigger to migrate. That was wrong: GitHub documents a route to Build L3 using artifact attestations generated inside a reusable workflow (checked 2026-11-25). ADR-006 already makes the pipeline a reusable workflow.

Revision 2 ruled out self-hosted runners entirely. Story P.2b level 2 needs one: the staged image has to run on a real OpenShift cluster before it is promoted to Red Hat, and the cluster is reachable only from inside. Revision 3 says exactly where a self-hosted runner may be used, and keeps it out of everything the provenance claim rests on.

## Decision
- **Build on GitHub Actions** (`.github/workflows/build-certify.yaml`, a reusable workflow per ADR-006). Keep the steps Konflux-shaped so a later move is a re-host, not a redesign:
  - Hermeto prefetch (ADR-003);
  - offline build;
  - SBOM;
  - CVE gate;
  - preflight;
  - push;
  - cosign sign + attest (ADR-008).
- **One self-hosted runner, for one job.** The `openshift` job of `build-certify.yaml` runs on a runner inside an OpenShift cluster that Stakater keeps for the runners of its public repositories and for nothing else (decided 2026-11-30; ⚠️ the cluster does not exist yet). It runs an already staged digest as a pod and reports the result. It never builds, pushes, signs or attests, it holds no publishing credential, and it is not part of the provenance claim. Build, staging, signing and the Red Hat steps stay on GitHub-hosted runners. It runs only in publishing runs, never on a pull request (ADR-002 rule 6). `tests/run.sh` fails if any other job uses a self-hosted runner. Design: `docs/planning/p2b-level2-openshift.md`.
- **Provenance claim.** We state the level we have checked, and no higher. Until we have assessed our setup against the SLSA v1 Build L3 requirements and recorded the result, the claim is L2.
- **Konflux is re-evaluated, not scheduled.** When any trigger below fires, we write a new ADR that decides whether to move. A trigger does not commit us to migrate.
  - ≥ 10 admitted images; **or**
  - a customer or tender requires something GitHub Actions cannot give: a build platform we host ourselves, or Conforma-style policy gates on release; **or**
  - the first SCO xpkg family is admitted.
- **Portability test**, to be kept true now: `image.yaml` and Containerfiles contain nothing GitHub-specific. Only CI definitions would move.

## Consequences
- \+ No platform work blocks the OpenCost pilot.
- \+ The strongest reason to run Konflux is now sovereignty and policy gating, not a SLSA level. That is a business decision, which is why it gets its own ADR when a trigger fires.
- − A self-hosted runner is not a sandbox for the code it runs. What protects this one: its cluster holds no other workload; it has its own service account with rights in one test namespace only; only merges to `main` and `publish` run by hand reach it; and the repository requires approval before a workflow from an outside contributor's pull request runs (checked 2026-11-30). ⚠️ That last one is a repository setting, not something this repository's files enforce.
- − A hosted GitHub runner is not a build platform we control. Customers who need that are not served until Konflux or an equivalent.

## Not doing
- Building our own Tekton pipelines from scratch: Konflux already packages them.
- Self-hosted GitHub runners for building, pushing, signing or attesting. They weaken the isolation the provenance claim rests on.
