# ADR-010: How the factory proves an image works

- **Status:** Accepted. Revision 2, 2026-12-03 (decision 9: the mutation check; decision 10: the test harness, two tiers; story T.2). Revision 1 is in `archive/`.
- **Date:** 2026-11-29
- **References:** `docs/references.md` §10. Red Hat Hummingbird's per-image tests (source read ✅), Docker Official Images' test suite (source read ✅), Chainguard's image testing (docs read ✅; its per-image tests are no longer public), OpenShift CI and Konflux integration tests (docs read ✅), Red Hat preflight (source read ✅: static checks only).

## Context
The factory's promise is an image a product can ship. Until now "passes checks" meant: it starts, it runs as a pod under restricted pod security, the scanners are clean, and, for two thirds of the images, one hand-written scenario passes. On 2026-11-29 the owner put it plainly: an image that starts is not an image that works, validation by "the product team will notice" is not validation, and nobody will believe a factory that cannot show its output works.

What the vendors who rebuild upstream software do was looked up the same day (`docs/references.md` §10). The finding that shapes this decision: **no vendor we could verify runs upstream's full end-to-end suite against each rebuilt image.** What they do is write their own scenarios, apply some tests to every image, install the accepted chart with their image, test again what is already published, and gate promotion on the result.

## Decision
An image is proven by layers, cheapest first. Each layer names who it is copied from.

1. **Structure** (labels, licences, user, package metadata). Have it: `test-image.sh`, `check-labels.sh`, `check-package.sh`, preflight. *Hummingbird global tests, preflight.*
2. **Every image has a functional test. No image is published on "it starts".** `functional/test.sh` is required (rule 21). An image that does not have one yet carries a waiver in `image.yaml`, `test.functionalWaiver`, with a reason and an expiry date at most 30 days ahead; after that date the rule fails. The waiver exists so the gap is written down and runs out, the way a temporary CVE exception does (ADR-008), not so it can be renewed for ever. *Hummingbird: every image has `tests-container.yml` and `tests-k8s.yml`.*
3. **A functional test covers the image's main jobs, not one of them, and has a control**: a step that would pass if the image did nothing must be shown not to. Tests stay hand-written scenarios, kept next to the image. *Hummingbird, Docker Official Images.*
4. **Tests applied to every image** ("global tests"), written once: for example that it keeps working after a restart with its data, and that nothing is written outside its declared writable paths. *Docker `globalTests`, Hummingbird `ci/default-tests`, dockle.* Partly built: `scripts/check-hygiene.sh`. One of them is ours, because no reference does it and an air-gapped product needs it most: **the image must start and serve with no route to the internet.**
5. **Upstream's chart, installed with our image**, where upstream ships one. *Chainguard, Bitnami (historical).* Done for Crossplane only.
6. **Images that only work together are tested together** (stacks). Have it for etcd. *OpenShift's payload tests.*
7. **A test takes any image reference**, so the published digests are tested again on a schedule, next to the daily re-scan. *Hummingbird `IMAGE_URL=`, Konflux's periodic integration tests.* Built: `.github/workflows/retest.yaml` does it daily and keeps one issue per image that fails.
8. **The result is published with the image**, as a signed attestation, and shown on the catalogue site. *Docker Hardened Images; the in-toto `test-result` predicate.* Built for the attestation: `scripts/test-result.sh` lists every check that passed, from the tests' own logs, and the publish step signs it and attaches it to the image with predicate type `https://in-toto.io/attestation/test-result/v0.1`. An image under a functional-test waiver gets `WARNED`, never `PASSED`. Not built yet: showing it on the catalogue site.

Not doing, and why: **running upstream's own end-to-end suite per image** as a standing gate. No reference does it, each suite needs its own harness, and most cannot take an image override. It is allowed per image where upstream's harness makes it cheap; it is not a rule.

**The product's own end-to-end run stays the product's.** The factory's proof does not depend on it and does not replace it.

9. **Every functional test must fail when the image does nothing** (revision 2, T.2 step 1). After the test passes, the smoke test replaces the image under test in place, fixtures untouched, by UBI minimal, and runs the test again; it must fail. For a Crossplane package the stand-in goes into its DeploymentRuntimeConfig. *No vendor we read does this; copied from mutation testing.* Built: `scripts/smoke-test.sh` (#139, #141).
10. **Two test tiers** (revision 2, T.2 step 0, chosen by the owner on 2026-12-03 after a spike, `docs/planning/t2-proven-images-next-level.md`):
    - **Per-image functional tests in bats-core**, from the pinned `bats/bats` image (`BATS_IMAGE`), run on the host by `scripts/bats.sh`, which prints the `ok`/`FAIL` lines the pipeline already reads and a JUnit report. New tests are written in bats with bats-assert; existing bash tests are converted when next changed. *Copied from Hummingbird's model (named cases, bash bodies) with a standard runner instead of a runner of our own.*
    - **Payload and upgrade tests in Go with `sigs.k8s.io/e2e-framework`** (Kubernetes SIGs, on `go test`), in `tests/e2e`. Conventions, so the tier does not drift into ad-hoc code: one feature per scenario with named `Setup`, `Assess` and `Teardown` steps; waiting with the framework's `wait` and `conditions`, not hand-written loops; shared helpers (the approved list, per-component readiness) in one internal package; images taken from the approved list (ADR-011), fixtures pinned by digest or checksum; each test shown once to fail against a broken image. *Copied from OpenShift CI's payload and upgrade jobs, which are Go; e2e-framework rather than Ginkgo because it stays on plain `go test`.*
    - Not chosen: Kyverno Chainsaw (dormant since mid-2026), Chainguard's harness (work in progress), KUTTL (asserts object state, which most of our checks are not) (`docs/references.md` §12).
    - The factory's own script tests (`tests/run.sh`) stay plain bash.

## What "passes checks" may claim
- With layers 1 to 3: "starts, runs under restricted pod security, and does these named jobs", listing what the test covers. Never "works".
- An image under a waiver says so wherever its status is shown.
- Still never "works on OpenShift" (CLAUDE.md) until it has run on one.

## Consequences
- \+ Every published image has evidence of doing its job, or a dated statement that it does not yet.
- \+ A dependency bump of ours that breaks behaviour has a chance of being caught before publish.
- − Each image costs more to add: a real scenario, and whatever it needs to talk to (a Keycloak, a Vault, a second peer).
- − Some tests need a second image of ours to make sense (a function needs something that produces resources). Those are pinned in `tools.env` like any tool.
- ⚠️ Layers 4, 7 and 8 are decided here and not built. Each is a step of story T.1.
