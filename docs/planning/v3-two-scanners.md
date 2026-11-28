# V.3 — the CVE gate uses two scanners

Story: `docs/roadmap.md` V.3 (👍 Approved by the owner's standing instruction of
2026-11-28 to proceed, after the rule "hold images to our gate" in ADR-002).
Driver: a scan of our own published images with grype on 2026-11-28.

## Why (one paragraph)

The gate ran one scanner, trivy. Scanning our ten published images with grype,
to compare with Red Hat's, showed fixable high-severity findings trivy does not
report in four of them: GO-2026-6107 and GO-2026-6114 in the etcd modules built
into `kcp`, `etcd-wrapper` and `etcd-backup-restore`, and GO-2026-6865 in
`klauspost/compress` in `opencost`. Each has a fixed version available. Those
images passed our gate, were published, and are shown on the catalogue site as
having no fixable critical or high finding. In the other direction, trivy
reports a finding in Red Hat's Prometheus that grype does not. So neither
scanner alone tells the truth the gate claims.

## Governing constraints

- ADR-008 decision 4 (revision 3, with this story): the gate is both scanners.
- ADR-002 rule 4: the severities and the patch SLA do not change.
- ADR-008 decision 6: exceptions stay OpenVEX; the same file goes to both.
- CLAUDE.md "Do not weaken a check": this only adds a way to fail.
- CLAUDE.md invariant 3: grype is pinned by digest in `tools.env`.
- CLAUDE.md "One step, one script": still `scripts/scan-image.sh`.

## Prior art

grype (Anchore), the scanner Red Hat uses for its own hardened images
(`images.redhat.com` shows "grype 0.122.1" on each image). Running more than
one scanner is common practice in image pipelines; no single source cited.

## Design

- `scripts/scan-image.sh`: after trivy, run
  `grype docker-archive:<image> --only-fixed --fail-on high`, with the image's
  VEX file when it has one. Both always run. Fail if either fails, naming which.
  Evidence gains `grype.txt`.
- The four affected images: their dependency patches are regenerated with the
  fixed versions (etcd 3.5.33 or 3.6.14; compress 1.20.2) and recorded as
  deviations.
- NOT changing in this story: `scripts/rescan-image.sh` (the daily re-scan),
  `scripts/auto-fix.sh` and the site's scan of our images, which stay on trivy.
  They read trivy's JSON; teaching them a second format is the follow-up.

## Checks (red first)

- `tests/run.sh`, with a stub engine playing both tools: passes when both are
  clean; fails when only trivy finds something; **fails when only grype does**;
  grype still runs after trivy fails; both reports are kept; grype is asked for
  fixable findings from high upwards; a VEX file goes to both.
- For real, by hand: the gate run on the locally built `etcd-wrapper` from
  before the fix fails, naming grype and the two etcd findings.
- End to end: the pull request's CI run, for all eleven images.

## Human steps and outward-facing actions

Merging publishes a new release of each of the four patched images. A person
authorises that.

## Out of scope

- The daily re-scan, the automatic fix and the site's scan of our images using
  grype as well. Follow-up; until then a finding only grype sees in an already
  published release is caught at the next build, not by the re-scan.
- Reconciling the two scanners' identifiers (GO-… and CVE-…) into one list.

## Done means

The gate runs both scanners; the unit checks are in `make verify`; the four
images build and pass the new gate in CI; ADR-008 revision 3 is in place with
revision 2 archived.
