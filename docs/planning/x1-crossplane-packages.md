# X.1 — Crossplane providers and functions as packages

- **Story:** X.1 in `docs/roadmap.md`
- **Decision:** ADR-005 (edited 2026-11-29 with what the spike below showed)
- **Written:** 2026-11-29. Asked for by the owner on 2026-11-29: "go back to
  crossplane and finish" four providers and three functions.

## Why (one paragraph)

SCO installs Crossplane providers and functions. Crossplane does not run an
image we hand it: it pulls a **package**, reads `package.yaml` from it,
installs the CRDs it finds there, and runs the package image itself as the
controller's pod. So a rebuilt controller image is useless unless it is also a
valid package. The factory needs a second kind of image, `kind: xpkg`, and a
test that a real Crossplane accepts it.

## Governing constraints

- ADR-005: one image that is both the runtime and the package; upstream's CRD
  API groups unchanged; admission per provider.
- ADR-003: built from source, network off. Nothing new is downloaded.
- ADR-002 rule 7 (no invention): the package format is Crossplane's own
  specification (`contributing/specifications/xpkg.md` in crossplane/crossplane).
- CLAUDE.md "One step, one script"; scripts run on bash 3.2 and 5; tools are
  pinned in `tools.env`.

## Prior art

- The xpkg specification: `package.yaml` MUST exist in the root of the image's
  filesystem. A layer annotated `io.crossplane.xpkg: base` is **preferred**; if
  no layer is annotated, "the flattened filesystem will be used".
- crossplane-runtime v2.5.0 `pkg/xpkg/client.go`, `ExtractPackageYAML`: reads
  the annotated layer, and otherwise the flattened filesystem.
- `crossplane xpkg build` (`pkg/xpkg/build.go`): parses `package/` (the
  `crossplane.yaml` and the CRDs), lints, and writes them as one YAML stream.
- `images/crossplane/functional/test.sh` already installs a provider into the
  Crossplane under test with a `DeploymentRuntimeConfig`.

## What the spike showed (2026-11-29, local kind, Crossplane 2.5.0)

provider-kubernetes v1.4.1, built on UBI 9 with a plain Containerfile that
writes `/package.yaml` (upstream's `package/crossplane.yaml` followed by every
file in `package/crds/`), **without the Crossplane CLI**:

- pushed to a registry in the cluster, Crossplane installed it: `Installed`
  and `Healthy` true, 9 CRDs created;
- its pod ran under restricted pod security as UID 1000680000, group 0, with a
  read-only root filesystem, set through a `DeploymentRuntimeConfig`;
- it did its job: an `Object` made a ConfigMap.
- Crossplane talks HTTPS to a registry named by a cluster DNS name and plain
  HTTP to one named by a private IP address, so the test uses the registry
  Service's cluster IP.

## Design

- **No Crossplane CLI and no packaging step.** A `kind: xpkg` image is built
  by the same pipeline as a container. Its Containerfile also writes
  `/package.yaml` in the build stage and copies it to the image root.
  ⚠️ This uses the specification's fallback, which it calls "primarily for
  backwards compatibility". If Crossplane ever drops it, the fix is one step
  that annotates the layer; the smoke test below would fail first.
- `image.yaml`: `kind: xpkg` and `package.type: provider | function`.
- `scripts/check-image.sh`:
  - rule 19: an xpkg has `package.type` of `provider` or `function` and its
    Containerfile copies to `/package.yaml`; a container has no `package`.
  - rule 14: an xpkg needs no `smoke.port`; its smoke test is the one below.
- `scripts/check-package.sh <package.yaml> <provider|function>`: exactly one
  `meta.pkg.crossplane.io` object, of the right kind; a provider has at least
  one CRD; every other object is a CRD; no `dependsOn` entry outside
  `stakater/` (ADR-005 rule 3). `scripts/test-image.sh` runs it on the
  `/package.yaml` of the built image.
- `scripts/xpkg-smoke.sh`: what `scripts/smoke-test.sh` runs for an xpkg in
  place of the generic pod. In the test namespace (restricted pod security):
  1. installs Crossplane from upstream's chart at the pinned version, running
     **our published Crossplane image** (`CROSSPLANE_IMAGE` in `tools.env`);
  2. starts a registry (`REGISTRY_IMAGE`) and pushes the image under test to
     it with crane, through a port-forward;
  3. creates a `DeploymentRuntimeConfig` (arbitrary UID, group 0, read-only
     root, no capabilities; the runtime image is the one loaded on the node)
     and a `Provider` or `Function` whose package is the pushed image;
  4. passes when the package is `Installed` and `Healthy`, its pod runs the
     image under test, and has not restarted.
  `scripts/xpkg-smoke-cleanup.sh` removes what is outside the namespace.
  `smoke.writable` in `image.yaml` (added with provider-helm) lists paths the
  pod gets as empty volumes, since its root filesystem is read-only.
  The image's own `functional/test.sh` runs afterwards, as for any image.
- First package: `images/provider-kubernetes`. The others follow one by one;
  each is admitted on its own (ADR-005 rule 6).

## Checks (red first)

- `tests/run.sh`:
  - rule 19: an xpkg without `package.type` fails; with a wrong type fails; a
    Containerfile that does not write `/package.yaml` fails; a container with
    `package` fails; a good xpkg fixture passes without `smoke.port`.
  - `check-package.sh`: a good provider and a good function stream pass; no
    meta object, two meta objects, the wrong kind, a provider with no CRD, a
    non-CRD object, and an upstream `dependsOn` each fail.
- Image level, in CI: the pull request builds provider-kubernetes, and
  `test-image.sh`, the xpkg smoke test, its functional test, the CVE gate and
  Red Hat's preflight dry run all run on it. The preflight result answers
  ADR-005 open question 1.
- The functional test is shown to fail in a namespace without the provider.

## Human steps and outward-facing actions

- Ask Red Hat whether a provider or function image is accepted as an operand
  of a certified SCO operator (ADR-005 open question 2). A person asks.
- Merging publishes the package to GHCR. Not without the owner's word.
- Partner Connect components: none set here.

## Out of scope

- Signing or annotating package layers the way `crossplane xpkg push` does.
- A Crossplane stack test (our Crossplane built from the same checkout, with
  every package). The smoke test uses the published Crossplane image.
- `ImageConfig` for mirrors and signature verification (ADR-005 rule 4).
- Upjet "family" providers and their `dependsOn` rewriting, until one is added.
- `scripts/new-image.sh` does not scaffold an xpkg yet.

## Done means

- `make verify` passes with the new cases.
- CI on the pull request: provider-kubernetes builds offline, a real Crossplane
  installs it under restricted pod security, it creates an object, the CVE
  gate passes, and the preflight dry run result is recorded in ADR-005.
- ADR-005, `docs/references.md`, README, CLAUDE.md layout and the roadmap say
  what is true.
