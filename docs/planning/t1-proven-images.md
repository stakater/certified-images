# T.1 — the factory proves each image works

- **Story:** T.1 in `docs/roadmap.md`
- **Decision:** ADR-010
- **Written:** 2026-11-29. Asked for by the owner the same day: the factory
  must verify its own images, independent of the products that use them.

## Why (one paragraph)

"It starts" is not "it works". Seven of the 21 images were published with no
test of what they do, and the others with one scenario each. A product team
finding the breakage is not validation, and a dependency bump of ours, which
upstream never tested, is exactly the change that can break behaviour without
breaking start-up. The vendors who do this for a living write their own
scenarios for every image and test again what they have published
(`docs/references.md` §10). This story copies that.

## Governing constraints

- ADR-010: the layers, and what "passes checks" may claim.
- ADR-008 decision 6: a temporary exception has an owner, a reason and an
  expiry of at most 30 days. The functional-test waiver follows it.
- CLAUDE.md: a functional test must be shown to fail without the thing it
  tests; a check that cannot run must fail; every image a test deploys is
  pinned by digest in `tools.env`; scripts on bash 3.2 and 5.
- `docs/planning/f1-functional-tests.md`: how a functional test is run.

## Prior art

`docs/references.md` §10: Hummingbird (every image has tests; shared and
global tests; a published image can be tested), Docker Official Images
(small per-image tests, global tests), Chainguard (chart install), Konflux
(tests gate promotion), Docker Hardened Images (results as an attestation).

## Where we start (2026-11-29)

| | Images |
|---|---|
| Functional test | crossplane, dex, etcd-backup-restore, etcd-druid, etcd-wrapper, function-kcl, kcp, kube-state-metrics, netbird-management, openbao, prometheus, provider-helm, provider-kubernetes, reloader-operator |
| None | function-auto-ready, function-environment-configs, provider-keycloak, provider-vault, netbird-signal, netbird-relay, opencost |

## Design, in steps. Each step is one or more pull requests and ends demo-able.

**Step 1 — no image without a functional test (this pull request).**
- `scripts/check-image.sh` rule 21: `functional/test.sh` exists and is
  executable, **or** `image.yaml` has `test.functionalWaiver` with `reason`
  and `until` (a date). The rule fails if the date has passed or is more than
  30 days ahead. An image may not have both.
- Functional tests written now:
  - `opencost`: it answers an allocation query with the cost data it computed
    from the Prometheus the smoke test already gives it.
  - `provider-vault`: against **our OpenBao** (dev mode), the provider creates
    a secrets engine mount, and OpenBao lists it.
  - `function-auto-ready` and `function-environment-configs`: each in a real
    composition, next to **our function-kcl**, which makes the resources. A
    function that only marks or selects cannot be tested alone.
  - `provider-keycloak`: a Keycloak runs in the test namespace (upstream's
    image, `KEYCLOAK_IMAGE`); the provider creates a realm, Keycloak answers
    for it, and it is deleted again.
- Waivers until 2026-12-29, each with what its test needs:
  - `netbird-signal`, `netbird-relay`: two NetBird peers; that is the NetBird
    stack test, which needs peers allowed to make a network interface.
- Helper images come from `tools.env`: `OPENBAO_IMAGE` and
  `FUNCTION_KCL_IMAGE`, our own published builds, by digest.

**Step 2 — the remaining tests.** provider-keycloak (a Keycloak in the test
namespace: done with step 1). The NetBird stack test for the signal and relay
servers.

**Step 3 — tests for every image, written once** (`docs/references.md` §10,
the table of concrete checks). Run by `scripts/test-image.sh` on the built
image, so they need no cluster:
- the entrypoint passes a command through, where the image has a shell-less
  equivalent: its own `--help` and `--version` (Docker `override-cmd`);
- every shipped binary reports the pinned upstream version (Hummingbird
  `versions`);
- image metadata matches `image.yaml`: exposed ports, numeric USER,
  entrypoint, working directory (Hummingbird `image-metadata`);
- `PATH` has no `.`, empty or relative entry (Hummingbird `root-path-no-dot`);
- no password hashes, no empty root password (Docker
  `no-hard-coded-passwords`); no setuid or setgid files beyond the base
  image's (dockle `CIS-DI-0008`);
- it stops within 10 seconds of SIGTERM with exit code 0 (Hummingbird
  `shutdown`);
- a bad configuration gives a non-zero exit and a message, where the image
  takes one (Hummingbird `exit-on-invalid-kubeconfig`).
- **ours to add, nobody else does: it starts and serves with no route to the
  internet.** Done in the smoke test, not in `test-image.sh`: a network policy
  lets the pod reach the cluster and the Kubernetes API server only. A policy
  takes a moment to apply to a new pod, and a fetch in the first second gets
  through (found by the self-test fixture), so an init container holds the
  image back until the internet is out of reach, and fails if it never is.
  Covered: every image tested as one pod, every Crossplane package,
  and every image that deploys itself except one. ⚠️ Not `crossplane`: its
  job includes pulling packages from a registry, and its functional test
  installs one from upstream's. Testing it with no route out needs that
  package served from inside the cluster first.
- Status 2026-11-29: the first six checks are `scripts/check-hygiene.sh`
  (all 21 images pass). The version check is rule 22 and a step of
  `scripts/test-image.sh`: 10 images name the command that prints their
  version; 11 say why they have none (three functions and etcd-wrapper compile
  none in; seven compile one in but have no flag that prints it). Shutdown is
  in the smoke test for images run as one pod: deleted, the pod must be gone
  within 15 seconds (it would be killed at 30). ⚠️ Not for packages or images
  that deploy themselves, and the exit code is not seen. Still to do: a bad
  configuration.

**Step 4 — more than one scenario per image.** Each functional test is
reviewed against the list Hummingbird has for the same software, where it has
one (etcd 13 scenarios, prometheus 7, dex 6, kube-state-metrics 6):
persistence across a restart and a SIGKILL for the stateful ones, a
configuration reload, TLS. The review's outcome per image is recorded in its
`image.yaml`.

**Step 5 — upstream's chart with our image**, where a chart exists: install
with the image overridden, then run the chart's own `helm test` (the
`ct install` pattern).

**Step 6 — published digests are tested again**, daily, next to the re-scan,
without rebuilding (Konflux's periodic integration tests, Hummingbird's
`IMAGE_URL=`): the smoke and functional tests take a registry reference.
Built 2026-11-29: `scripts/retest-image.sh` pulls the newest published
release and runs `scripts/smoke-kind.sh` on it; `.github/workflows/retest.yaml`
runs it daily for every image; `scripts/report-test.sh` opens, updates or
closes one issue per image. ⚠️ `test-image.sh` (labels, hygiene) is not part
of the re-test: it compares labels with the checkout that built the image.

**Step 7 — the result travels with the image**: an in-toto `test-result`
attestation (`https://in-toto.io/attestation/test-result/v0.1`) listing the
tests that passed, signed like the SBOM, and a "tested" line on the catalogue
site.
Built 2026-11-29, the attestation: `make test-image` and `make smoke` keep
their output in the evidence directory; `scripts/test-result.sh` turns it into
the predicate (a check is listed only if its `ok` line is in a log; a failure
or a missing log gives no predicate; a waiver gives `WARNED`); the publish
step attaches it with `cosign attest`. To read it:
`cosign verify-attestation --type https://in-toto.io/attestation/test-result/v0.1 ...`
with the same identity flags as for the SBOM. ⚠️ Not built: the site.

## Checks (red first)

- `tests/run.sh`, rule 21: the good fixture has a functional test; without one
  the rule fails; a waiver with a reason and a date within 30 days passes; a
  waiver with no reason, no date, a date in the past, or a date too far ahead
  fails; a waiver next to a test fails. "Today" is pinned in the tests.
- Each new functional test is run in a namespace without its image and must
  fail; the output goes into the pull request.
- Image level, in CI: every image's job runs its functional test.

## Human steps and outward-facing actions

- None in step 1. Merging rebuilds and publishes the images whose directory
  changed. Not without the owner's word.

## Out of scope

- Running upstream's own end-to-end suites (ADR-010: allowed, not a rule).
- A real OpenShift cluster.
- The products' own end-to-end tests.

## Done means (step 1)

- `make verify` passes with rule 21 and its cases.
- Every image has a functional test or a dated waiver; CI is green.
- README shows, per image, "functional test" or "waived until".
