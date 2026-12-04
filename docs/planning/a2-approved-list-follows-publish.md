# A.2 — the approved list follows each publish, through a pull request

Story: `docs/roadmap.md` A.2 (📝 Draft; the owner asked for this work on
2026-12-04 and approves it on its PR). Driver: after a factory image is
published, a person copies its new digest into `approved/images.yaml` by hand,
and many images are being added now. ADR-011 already names this as the
follow-up: "Renovate or the publish workflow can open it for `factory`
entries".

## Why (one paragraph)

The approved list (ADR-011) is only useful if it holds the digests products
should move to. Every publish makes a new factory digest, and today a person
reads it from the run and edits the list by hand. That is slow, easy to get
wrong (a digest copied from the wrong run), and is falling behind as images
are added. The publish run already knows the name, digest and tag; it should
write them into the list and leave the decision, merging, to a person.

## Governing constraints

- ADR-011 decision 7: a change to the list is a pull request, reviewed and
  merged by a person. The workflow only opens it; it never merges.
- ADR-011 decision 4: only `source: factory` entries are the factory's to
  change. `redhat` and `stakater` entries are never touched.
- ADR-002: consumers reference by digest. The digest added is the one the
  publish pushed, signed and attested; the tag is only a label.
- ADR-007 ("one step, one script"): the edit is `scripts/approved-add.sh`,
  which runs the same on a laptop; the workflow only calls it.
- CLAUDE.md: `auto/fix-*` branches belong to the re-scan. This uses
  `auto/approved-<run id>`.
- CLAUDE.md: secrets by reference. The job uses the workflow's own token only.
- Hardened Actions (SA-9816's bar): SHA-pinned actions, the job's permissions
  limited to `contents: write` and `pull-requests: write`, harden-runner in
  audit mode, no image code run in the job.

## Prior art

`docs/references.md` §11, the Kubernetes image promoter: its `kpromo pr`
command opens the pull request that adds a new digest to a project's
`images.yaml`, and a person approves it through `OWNERS` (⚠️ known, not
re-read on 2026-12-04; verify by reading `kubernetes-sigs/promo-tools`
`cmd/kpromo/cmd/pr`). Copied: a tool writes the digest into the list, a
reviewed pull request promotes it. The re-scan's fix pull request
(`rescan.yaml`) is the in-repository pattern for opening it.

## Design

1. `scripts/approved-add.sh <name> <digest> <tag>`:
   - refuses a malformed name, a digest that is not `sha256:<64 hex>`, tag
     `latest`, an entry whose source is not `factory`, and a name with no
     `images/<name>/image.yaml`;
   - existing factory entry: inserts `"<digest>": ["<tag>"]` after the last
     digest line of its `dmap`. Older digests stay approved until a person
     removes them;
   - no entry yet: inserts a new one after the last factory entry, with
     `purpose` from `images/<name>/image.yaml` `summary`, `source: factory`,
     `repository: ghcr.io/stakater/ubi/<name>`;
   - digest already there: says so, changes nothing (idempotent);
   - edits as text (awk), so comments and layout survive, then runs
     `approved.sh lint` on the result and writes the file only if it passes.
     Reads YAML with the pinned yq, like every other script. bash 3.2 and 5.
2. `build-certify.yaml`: after the GHCR release is complete (pushed, signed,
   attested, provenance), a staged run uploads an artifact
   `published-<name>` holding one line, `<name> <digest> <tag>`. Artifacts,
   not job outputs: a matrix of reusable-workflow calls keeps only one leg's
   outputs.
3. `publish.yaml`, new job `approve` (after `publish`, `always()`, so the
   images that did publish are added even if another leg failed):
   checks out `main`, downloads `published-*`, runs `approved-add.sh` for
   each, and if the file changed pushes `auto/approved-<run id>` and opens one
   pull request titled `Approved list: add <images> releases`, its body
   listing each image, tag, digest and the run's URL. Nothing changed, no
   pull request.

Not changing: `approved.sh` and its rules; the in-use files (moving a product
to a digest is still that product's decision); `redhat` and `stakater`
entries; who merges.

## Checks (red first)

`tests/run.sh`, unit level, against `tests/fixtures/approved/images.yaml`:

- a new digest for an existing factory entry is exactly one added line, and
  the old digests stay;
- a factory image with no entry gets the full entry (purpose from
  `image.yaml`), and the result passes `approved.sh lint`;
- a `redhat` entry and a `stakater` entry are refused;
- a malformed digest, tag `latest`, and a name with no `images/<name>` are
  refused;
- a second run with the same arguments changes nothing.

Static: shellcheck and actionlint (`make verify`). The workflow job itself can
only be seen working on the first publish after merge; the first run's pull
request is the evidence.

## Human steps and outward-facing actions

- Settings → Actions → General → Workflow permissions → "Allow GitHub Actions
  to create and approve pull requests" (`docs/setup.md` 2a). Without it the
  branch is pushed and the run warns that the pull request could not be
  opened.
- Review and merge each pull request. A pull request opened with the
  workflow's token does not start other workflows, so `verify` does not run on
  it by itself: run it by hand (Actions → verify → Run workflow on the
  branch) or close and reopen the pull request. Giving the job
  `actions: write` to start it, as the re-scan does, was left out to keep the
  job's permissions to the two asked for.
- Approve this story (on its pull request).

## Out of scope

- Removing old digests: a person does it, when no product uses them.
- Updating `approved/in-use/<product>.yaml`: each product moves on its own.
- Red Hat and Stakater entries: not published here.
- Auto-merge: never (ADR-011 decision 7).

## Done means

A merge that publishes images opens one pull request adding their digests to
`approved/images.yaml`, or none if they are already there; `approved-add.sh`
is covered by the checks above; `make verify` passes; ADR-011, the README,
CLAUDE.md and `docs/setup.md` say how the list is kept current.
