# K.1 — an image built from two pinned sources: function-kcl and its KCL engine

- **Story:** K.1 in `docs/roadmap.md`
- **Decision:** ADR-003 revision 6 (decision 10)
- **Written:** 2026-11-29. Decided by the owner the same day: "we are hard
  dependent on kcl for now, so we have to go with option B".

## Why (one paragraph)

SCO's compositions are written in KCL, so SCO needs `function-kcl`. That
function is Go, but the KCL engine it runs is not: its Go dependency
`kcl-lang.io/lib` carries a prebuilt Rust library, `libkcl.so`, that is
embedded in the function's binary and loaded at run time. Building only the Go
part would ship a binary someone else built, which is the one thing this
factory exists not to do (ADR-002 rule 2), and one our scanners cannot see
into. So the engine has to be built here too, from its own source.

## What stands in the way (looked at 2026-11-29)

1. **The engine is a second upstream.** It lives in `kcl-lang/kcl`, not in
   `crossplane-contrib/function-kcl`. The pipeline fetched one source per image.
2. **Its version has no tag.** function-kcl v0.12.3 (the latest release) uses
   KCL 0.12.5. `kcl-lang/kcl` has no tag for any 0.12 version; its tags go from
   v0.11.2 to v0.13.0. There is a commit `8867ec75a64beb038964b7db849d7e67dfdc002e`,
   "chore: bump workspace version to 0.12.5" (2026-08-29), the same day the
   binding library released v0.12.5.
3. **KCL commits no `Cargo.lock`.** It is in the repository's `.gitignore`, at
   every version. The versions of the 500-odd Rust crates upstream compiled are
   recorded nowhere, and Hermeto's `cargo` fetcher needs that file.

## Governing constraints

- ADR-002 rule 2: build from source, never re-ship a binary. This story is
  what it takes to keep that rule for this image.
- ADR-003 decision 1 (pin by commit), 2 and 4 (Hermeto, typed fetchers), 3
  (network off), 6 (patches touch dependency manifests and lockfiles only),
  8 (stages in other languages), 9 (the "runs on UBI" check for a C library).
- ADR-002 rule 7 (no invention): Hermeto's `cargo` fetcher and `cargo build
  --locked --offline` are the standard tools; `go:embed` of a file in a Go
  module is how upstream ships the engine.
- CLAUDE.md: tools pinned by digest; scripts on bash 3.2 and 5.

## What the spikes showed (2026-11-29, local)

- KCL at `8867ec75` builds `libkcl.so` with Rust 1.91 (the version upstream's
  CI uses) in about 4 minutes, with a lockfile made by `cargo
  generate-lockfile`: 541 packages, 509 of them from crates.io.
- The library needs only `libc`, `libm` and `libgcc_s`, and no glibc symbol
  newer than 2.34. UBI 9 minimal has all three (glibc 2.34, libgcc 11.5).
- See "Evidence" in the pull request for the offline build.

## Design

**Pipeline (small, general):**

- `image.yaml` `build.extraSources`: a list of
  `{path, repo, commit, version | untagged}`. `scripts/fetch-source.sh`
  fetches each one, at exactly `commit`, into `src/<path>`, before patches are
  applied. With `version` the tag must point at the commit, as for the main
  source. Without a tag, `untagged` must say why and what identifies the
  commit; there is no silent third way.
- Patches may now also add or change `Cargo.lock` (a lockfile, ADR-003
  decision 6).
- A deviation that only adds a lockfile fixes no vulnerability, so
  `kind: lockfile` is allowed without `fixes` (rule 12). Every other deviation
  still needs them.
- `scripts/check-image.sh` rule 20: the shape of `build.extraSources`.

**The image:**

- `build.extraSources`: `kcl-lang/kcl` at `8867ec75…` into `_sources/kcl`,
  `untagged`.
- `patches/0001-add-kcl-cargo-lock.patch` adds `_sources/kcl/Cargo.lock`.
- `build.prefetch`: `gomod` for the function and `cargo` for `_sources/kcl`.
- Containerfile, three stages:
  1. **engine** (Rust, pinned by digest): `cargo build --release --locked
     --offline`; fails if `libkcl.so` needs a glibc symbol newer than 2.34 or a
     library other than `libc`, `libm`, `libgcc_s` (ADR-003 decision 9).
  2. **build** (Go): replaces the prebuilt `libkcl.so` in the Go module with
     ours **before** compiling, and fails unless the two differ and the file in
     place afterwards is ours. Upstream's prebuilt library is then not in the
     binary.
  3. **runtime** (UBI): the function, `/package.yaml`, and the SHA-256 of our
     engine in `/licenses/libkcl.so.sha256`.
- At run time the function writes the embedded engine to `KCL_LIB_HOME` and
  loads it, so that directory must be writable (`smoke.writable`).

## Checks (red first)

- `tests/run.sh`:
  - fetch-source: an extra source is fetched at its commit into its path; a
    tag that points elsewhere fails; neither `version` nor `untagged` fails; a
    path that leaves the source directory fails; a patch may add `Cargo.lock`
    inside an extra source, and still may not touch source code.
  - check-image: rule 20 on a malformed entry; rule 12 accepts a `kind:
    lockfile` deviation without `fixes` and still refuses any other without.
- Image level, in CI: the engine builds with the network off; the function
  builds with it; Crossplane installs the package.
- Functional test: a composition whose pipeline is function-kcl creates a
  ConfigMap from KCL source, and **the engine the function loaded has the
  SHA-256 recorded in the image**, which is the one built here.

## Known gaps (each recorded with ⚠️ where it lives)

- **The lockfile is ours, not upstream's.** We resolved the crate versions on
  2026-11-29; upstream's own build used whatever was current on its build day.
  Same source, possibly different dependency versions. It must be regenerated
  deliberately, never silently.
- **The commit is identified, not tagged.** If upstream tags 0.12.5 elsewhere
  later, compare.
- **The CVE gate does not see the Rust crates.** They are compiled into a
  library that is embedded in a Go binary. Hermeto's dependency SBOM lists
  them; scanning that SBOM in the gate is a follow-up.
- **Upkeep.** Every function-kcl bump means finding the matching KCL commit and
  refreshing the lockfile. From function-kcl's next release (KCL 0.13, which is
  tagged) the commit question goes away; the lockfile question does not.
- KCL can load modules from git or OCI at run time; the image has no `git`.

## Human steps and outward-facing actions

- Ask KCL upstream to commit `Cargo.lock` and to tag 0.12.x. A person does.
- Merging publishes the image. Not without the owner's word.

## Out of scope

- Scanning Hermeto's dependency SBOM in the CVE gate.
- A general "many sources" feature beyond what this image needs.
- function-kcl on KCL 0.13 (no release yet).

## Done means

- `make verify` passes with the new cases.
- CI: function-kcl builds offline in all three stages, Crossplane installs it
  under restricted pod security, the composition test passes and proves the
  engine is ours, both scanners and the preflight dry run pass.
- ADR-003 revision 6, the roadmap, README, CLAUDE.md and the licence notes say
  what is true.
