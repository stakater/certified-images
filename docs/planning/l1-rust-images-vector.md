# L.1 — Rust as an image's main language, starting with Vector

Story: `docs/roadmap.md` L.1 (👍 approved by the owner 2026-12-04: "work on
#122 … and finish them end to end"). Driver: GitHub issue #122, Jira SA-9832.
SCO collects and ships its audit logs with Vector
(`docker.io/timberio/vector:0.61.0-distroless-libc` in SCO's `audit-vector`
chart). Owner, 2026-12-02: the factory builds Vector, for OpenShift and
vanilla Kubernetes alike; Red Hat's Vector is part of OpenShift Logging, for
another purpose, and cannot serve SCO's audit pipeline.

## Why (one paragraph)

Every image so far is a Go program (one with a Rust library as a second
source, function-kcl). Vector is Rust all the way, with C parts built by its
crates (vendored OpenSSL, librdkafka through cmake, protobuf code generated
by `protoc`). The factory's rules still hold: pinned commit, dependencies
prefetched by a typed Hermeto fetcher, no network in the build, every input
pinned by digest, two scanners that must see what was compiled in. Today two
of those are not met for Rust as a main language: there is no template or
rule set for it, and the scanners do not see Rust crates (ADR-003 decision
10, known gap). Shipping Vector without closing the second gap would make
"no fixable critical or high vulnerability" a claim nobody checked.

## Governing constraints

- ADR-002 rule 1 (admission): (a) owner's decision above; (b) **MPL-2.0 needs
  a person's sign-off**: the owner's decision of 2026-12-02 to build Vector,
  confirmed 2026-12-04, is recorded as that sign-off; MPL-2.0 obliges us to
  offer the source of MPL-covered files we ship, which the pinned commit in
  `image.yaml` and the label `com.stakater.upstream.commit` already do
  (`docs/licences.md`); (c) released 2026-11-30 (v0.63.0); (d) SCO.
- ADR-003: pinned commit; Hermeto `cargo` fetcher on upstream's committed
  `Cargo.lock`; `--network=none`; **no generic fetcher** (rule 6).
- ADR-004: every base and toolchain image pinned by digest; decision 9: the
  binary must run on the UBI runtime's glibc.
- ADR-008: two scanners; ADR-010: functional test with a control, re-run,
  mutation, upgrade test (Vector keeps no state SCO relies on across
  restarts beyond its buffer; see Design).

## Prior art

- **Red Hat OpenShift Logging** builds Vector hermetically in Konflux with
  cachi2/Hermeto's cargo prefetch (⚠️ to read: the `ViaQ/vector` fork's
  `Containerfile` and `.tekton` pipeline, for how they provide `protoc` and
  `cmake` offline and which features they build). This is the reference to
  copy for the build.
- **Chainguard/Wolfi** builds `vector` with `cargo-auditable`, so scanners
  read the crates from the binary (⚠️ to read: wolfi-dev/os `vector.yaml`).
- Vector's own release builds: `--no-default-features --features
  target-x86_64-unknown-linux-gnu` (⚠️ to confirm in its Makefile).

## Design

**Step 0, spike (red first):** can Vector v0.63.0 build offline here?
Answers needed, each shown with a real build:
1. **Toolchain:** Rust 1.100 (upstream's `rust-toolchain.toml`), pinned by
   digest; Debian-based like function-kcl's, or UBI-based if `protoc`/`cmake`
   must come as RPMs.
2. **`protoc`, `cmake`, `perl`:** from the toolchain image if it has them;
   else Hermeto's **rpm** prefetch (a typed fetcher, allowed) on a UBI-based
   build stage, as Red Hat does; never the generic fetcher.
3. **Features:** exactly upstream's release feature set for x86_64 Linux,
   so the binary is upstream's product, not a cut-down one.
4. **glibc:** the binary passes decision 9's check on UBI 9.

**Then the image** (`images/vector/`, via the add-image skill and a new
`scripts/templates/rust/`):
- `image.yaml`: `prefetch: [{"type": "cargo", "path": "."}]` (plus `rpm` if
  step 0 needs it); `staging.visibility: public` (owner, 2026-12-04);
  consumers SCO.
- **The CVE gate sees the crates:** the image carries upstream's exact
  `Cargo.lock` at `/usr/share/vector/Cargo.lock`, which trivy and grype both
  scan as a Rust lockfile. Conservative: it lists every locked crate, also
  ones a feature did not compile. `cargo-auditable` (Chainguard's way) is the
  later improvement if the toolchain can carry it offline. A unit check
  fails if a Rust image has neither.
- **Functional test** (bats): SCO's own pipeline shape. An `http_server`
  source receives audit events, a VRL `remap` transforms them, a `filter`
  drops what SCO drops, an `aws_s3` sink writes to an S3-compatible store
  pinned in `tools.env`, and `prometheus_exporter` exposes
  `internal_metrics`. Control: the bucket is empty before; a filtered event
  never arrives. Re-runnable, and fails with the do-nothing stand-in.
- **Upgrade test:** Vector's disk buffer on a PVC: events accepted by the
  previous release while the sink is down are delivered by the new build
  after it takes over the volume.

**Not changing:** the pipeline's gates; Go images.

## Checks (red first)

- `tests/run.sh`: check-image accepts `cargo` as the only prefetch type for
  `kind: container`; a Rust image without a shipped `Cargo.lock` (or
  auditable data) fails; the template scaffolds and passes once filled in.
- The spike's build log is the evidence for step 0.
- CI: the vector job green with the functional test (twice), mutation and
  upgrade lines; both scanners report the crates (a known-vulnerable crate in
  a fixture lockfile must be found).

## Human steps and outward-facing actions

- Merging (publishes): the owner (authorized for this story's PRs when green).
- Partner Connect component: later, by a person.

## Out of scope

- cargo-auditable (later improvement, above).
- Other Rust images.
- SCO's move from 0.61.0 to the factory's v0.63.0: SCO's chart change (SA-9832).

## Done means

The spike answered with a real offline build; `images/vector` green in CI
with functional (twice), mutation and upgrade; both scanners see the crates;
published; on the approved list, SCO's in-use entry moved; ADR-003 revised
for Rust as a main language; this doc, the roadmap and `docs/testing.md`
updated; ⚠️ marks above resolved or kept with what would resolve them.
