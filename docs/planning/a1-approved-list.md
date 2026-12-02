# A.1 — one approved list of images, and SCO's images classified against it

Story: `docs/roadmap.md` A.1 (👍 approved by the owner on 2026-12-02). Driver:
Jira epic SA-9801 ("Only approved images in SCO"), stories SA-9802 (one list
every check reads) and SA-9803 (classify every image in a `scobasic` install).
The owner chose this repository as the list's home on 2026-12-02.

## Why (one paragraph)

Every layer of SA-9801 asks one question: is this image allowed? That covers the
pull request that adds an image, publishing, the release gate in
`stakater/registry`, admission on our clusters and a daily inventory. Today
nothing answers it, so each chart decides for itself. The review of 2026-12-02
found alpine and busybox helpers, three `oc` images, untagged and `latest`
references, version skew, and components the factory already rebuilds still
pulled from upstream. Until one list exists, every later layer would keep its
own copy.

## Governing constraints

- ADR-011 (new, this story): one list in this repository, one entry per tool,
  digests approved, three sources, `scripts/approved.sh` the only reader.
- ADR-002 rule 1 and rev 13: Red Hat images are used where Red Hat ships them
  and they pass our line; the factory builds the rest. The list records those
  decisions; it does not change them.
- ADR-002: consumers reference artifacts by digest only. The list approves
  digests, never tags.
- CLAUDE.md: claims match evidence. An entry does not mean "certified" or
  "works on OpenShift". Unverified decisions carry ⚠️.
- CLAUDE.md: a check that cannot run must fail. `approved.sh` fails when the
  list cannot be read.
- Scripts run on bash 3.2 and 5. YAML is read with the pinned `yq`
  (`scripts/yaml-to-json.sh`).

## Prior art

`docs/references.md` §11: the Kubernetes image promoter's `images.yaml`
(entry name, `dmap` from digest to tags, `OWNERS` approves changes), and
Iron Bank's single approved registry.

## Design

New files:

- `approved/images.yaml`: the list.
  ```yaml
  images:
    - name: oc                     # the job; one entry per job
      purpose: oc in jobs and hooks
      source: redhat               # redhat | factory | stakater
      repository: registry.redhat.io/openshift4/ose-cli-rhel9
      dmap:
        "sha256:29fe…": ["v4.22"]
  ```
- `approved/in-use/sco.yaml`: what a `scobasic` install runs today (the
  50 images of the SA-9626 capture), each with `reference`, `usedBy`,
  `group` (`redhat`, `factory`, `stakater`, `rebuild`, `open`), `decision`,
  `target` (an approved entry's name, when there is one) and `tracking`
  (Jira key or GitHub issue).
- `scripts/approved.sh`:
  - `lint [list] [in-use...]`. List rules: L1 names unique; L2 repositories
    unique; L3 source is one of three, and the repository matches it
    (`redhat` only on `registry.access.redhat.com`, which needs no login, since SCO also runs on vanilla Kubernetes; `factory` also needs `images/<name>/`); L4 every `dmap` key is
    `sha256:<64 hex>` and there is at least one; L5 no tag `latest`; L6 a
    repository has a registry host and no tag or digest. In-use rules: U1
    group is one of six (`redhat`, `factory`, `stakater`, `rebuild`, `remove`, `open`); U2 a `target` names an entry on the list; U3
    `factory` and `redhat` need a target (a `stakater` image may have none yet: its digest needs `read:packages`, and the report shows it as pending); U4 `rebuild` and `remove` need
    `tracking`; U5 every image needs a `decision`.
  - `check <ref>...`: passes only when the repository is listed and its digest
    is in that entry's `dmap`. Reasons on failure: no registry, not pinned by
    digest, `latest`, not on the list, digest not approved.
  - `report <in-use file>`: one line per image in use with its status, then
    counts. Statuses: approved, change (to the target), rebuild, open, pending. Exit 0 (report mode).
- `Makefile`: `check-approved` (runs `lint`), part of `make verify`.
- `tests/fixtures/approved/`: a good list and in-use file; `tests/run.sh`
  breaks each rule once.

Not changing: the image pipeline, `image.yaml`, the catalogue site (it can
show the list later), anything in SCO's repositories.

## Checks (red first)

Unit level, in `tests/run.sh`, written before `approved.sh`:

- lint passes on the good fixture, and fails with its rule id on: a duplicate
  name (L1), a duplicate repository (L2), an unknown source or a repository
  that does not match its source (L3), a short digest or an empty `dmap` (L4),
  a `latest` tag (L5), a repository with a tag (L6); an in-use target that is
  not on the list (U2), a `factory` image with no target (U3), a `rebuild`
  with no tracking (U4).
- check passes for a listed repository at an approved digest; fails, with
  the reason, for: an approved repository at an unapproved digest, a tag
  without a digest, `latest`, a reference with no registry, a repository not
  on the list.
- `make verify` lints the real list and SCO's in-use file.

## Human steps and outward-facing actions

- **Approving the decisions.** The PR proposes a decision for each of the 50
  images. Approving the PR approves them; the SCO team should review
  `approved/in-use/sco.yaml`.
- **Enforcing review.** `main` has no branch protection and there is no
  CODEOWNERS. Until an admin protects `main` and a CODEOWNERS file names the
  approvers of `approved/`, review of the list is a convention.
- **Stakater's private images.** Their digests need `read:packages`. Someone
  with it (`gh auth refresh -h github.com -s read:packages`) resolves them and
  adds entries; until then the report shows them as not pinned.

## Out of scope

- The pull-request check in SCO's repositories (SA-9804), the release gate
  (SA-9810), admission (SA-9811), the inventory (SA-9812). They call
  `approved.sh check`.
- Crossplane packages (76 in the capture): next, in the same file.
- Making the changes the decisions call for (SA-9805, SA-9806, SA-9807, the
  rebuild issues #115 to #127).
- Showing the list on the catalogue site.

## Done means

The roadmap Done line; `make verify` green with the new tests; ADR-011 and
`docs/references.md` §11 merged; README and CLAUDE.md name `approved/` and
`scripts/approved.sh`; the SCO report pasted in the PR.
