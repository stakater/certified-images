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

## Design, in steps. Each step is one pull request and ends demo-able.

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
- Waivers until 2026-12-29, each with what its test needs:
  - `provider-keycloak`: a Keycloak server to manage.
  - `netbird-signal`, `netbird-relay`: two NetBird peers; that is the NetBird
    stack test, which needs peers allowed to make a network interface.
- Helper images come from `tools.env`: `OPENBAO_IMAGE` and
  `FUNCTION_KCL_IMAGE`, our own published builds, by digest.

**Step 2 — the remaining three, and deeper scenarios.** Keycloak; the NetBird
stack test; a second scenario for the images whose single one is thin. A
review of every existing test against "its main jobs" (ADR-010 §3).

**Step 3 — tests for every image.** Written once, run for all: survives a
restart with its data; writes nothing outside its declared writable paths.

**Step 4 — upstream's chart with our image**, as a standard test where a
chart exists.

**Step 5 — published digests are tested again**, daily, next to the re-scan:
the smoke and functional tests take a registry reference.

**Step 6 — the result travels with the image**: a signed attestation of what
was tested, and a "tested" line on the catalogue site.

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
