# Hardened Actions: what the workflows must meet

The factory's workflows hold the keys to everything it publishes: they push
to GHCR, sign with the repository's identity and submit to Red Hat. A
compromised workflow is a compromised image. This page says what every
workflow in `.github/workflows/` must meet, and what checks it. It is the
first repository to meet the bar of Jira epic SA-9816 ("Hardened Actions");
the references are in `docs/references.md` §14.

## The rules, and what enforces them

| Story | Rule | Enforced by |
|---|---|---|
| SA-9818 | Every action is pinned by a full 40-character commit SHA, with the version in a comment (`@<sha> # v1.2.3`). This repository's own reusable workflow (`./.github/workflows/build-certify.yaml`) is exempt: it is the same commit. Renovate's `github-actions` manager (in `config:recommended`) keeps the SHA and the comment current | `tests/run.sh` "workflows: every action is pinned by commit SHA with a version comment"; zizmor `unpinned-uses` |
| SA-9819 | Every workflow declares top-level `permissions` (`contents: read`, or `read-all` for Scorecard, which its documentation asks for), and nothing uses `write-all`. A job that writes asks for exactly that, with a comment saying why. The exception is `build-certify.yaml`: it is only called (`workflow_call`), and its callers set the grant, which a called workflow can only lower | `tests/run.sh` "workflows: every workflow declares top-level permissions, none write-all"; zizmor `excessive-permissions` |
| SA-9820 | zizmor audits every workflow: template injection, persisted credentials, dangerous triggers, inherited secrets, cache poisoning, unpinned actions and the rest of its default set | `make lint-workflows-security`, part of `make verify` and so of the `verify` check on every pull request; `tests/run.sh` "zizmor rejects an insecure workflow" |
| SA-9821 | StepSecurity harden-runner is the first step of every job, so it sees every connection the job makes. Today in `egress-policy: audit`: it records, it blocks nothing. **One exemption, by label:** jobs on the self-hosted OpenShift runner (`openshift-smoke`). harden-runner's action monitors GitHub-hosted VMs; on a runner pod in a Kubernetes cluster it monitors nothing unless StepSecurity's own agent is installed in that cluster (their Actions Runner Controller support, a paid tier), so the step would claim monitoring that does not happen. ⚠️ Read from StepSecurity's documentation, not tried on this runner. What stands in for it: those jobs hold no secret and only a read token, and are never reachable from a pull request (`tests/run.sh`) | `tests/run.sh` "workflows: every job's first step is harden-runner", "a job on the OpenShift runner (openshift-smoke) is exempt", "any other self-hosted runner still needs harden-runner first" |
| SA-9969 | **Only `stakater/actions`** (owner's rule, 2026-12-05; ADR-002 of [stakater/actions](https://github.com/stakater/actions)). Every `uses:` is `stakater/actions/<name>@<full sha> # vX.Y.Z`, a reusable workflow of `stakater/.github` pinned the same way, or this repository's own (`./`). Anything else fails, GitHub's own `actions/*` included. Temporary exceptions are listed below; each carries a `# TODO(SA-9969)` line right above it, and the check fails without it | `tests/run.sh` "workflows: every action comes from stakater/actions (or stakater/.github), pinned", and its failing cases (a third-party action, one pinned by SHA, an exception without its TODO, `actions/checkout` outside `scorecard.yaml`, a `stakater/actions` action by tag) |
| SA-9825 | OpenSSF Scorecard runs weekly and on every push to `main`, publishes its result (`publish_results: true`) and uploads it to GitHub code scanning | `.github/workflows/scorecard.yaml` |

Each rule in `tests/run.sh` runs on the real workflows and on
`tests/fixtures/bad/workflows/insecure.yaml`, a workflow that breaks all of
them, so each is shown to fail.

## stakater/actions: what replaced what, and what is still third-party

Pinned at `09de04add73747101087ba9f7e566860d064b91a # v0.1.0`; Renovate's
`github-actions` manager (in `config:recommended`) proposes new release SHAs,
grouped by the `stakater/actions` rule in `renovate.json` (⚠️ not yet seen
on a Renovate run: check the first `stakater/actions` PR is one PR moving
every pin). The replacement
table and caller changes are stakater/actions' `docs/migrating.md`.

| Was | Now | What changed for us |
|---|---|---|
| `actions/checkout` v6.1.0 | `checkout` (vendored v7.0.1) | Same inputs; every checkout here sets `persist-credentials: false`, so v6's move of the credential out of `.git/config` changes nothing |
| `actions/upload-artifact` v7.0.2 | `upload-artifact` (vendored v7.0.2) | Same code |
| `actions/download-artifact` v8.0.2 | `download-artifact` (vendored v8.0.2) | Same code; a digest mismatch already failed the step |
| `docker/login-action` v4.8.0 | `docker-login` | Password on stdin, one line (`GITHUB_TOKEN` is). No logout at job end: every login here is on a GitHub-hosted, ephemeral runner |
| `sigstore/cosign-installer` v4.1.4 (cosign v3.1.5) | `setup-cosign` (cosign v3.1.6) | Same major version as `COSIGN_IMAGE` in `tools.env`, so the site still reads the signatures |

Still third-party, each marked `# TODO(SA-9969)`:

| Action | Where | Why it stays | Story |
|---|---|---|---|
| `step-security/harden-runner` | first step of every GitHub-hosted job | stakater/actions is vendoring it; switch once released (the first-step rule already accepts `stakater/actions/harden-runner`) | SA-9969 |
| `actions/attest-build-provenance` | `build-certify.yaml` | no replacement in stakater/actions v0.1.0 | SA-9975 |
| `actions/upload-pages-artifact`, `actions/deploy-pages` | `site.yaml` | no replacement in stakater/actions v0.1.0 | SA-9976 |
| `ossf/scorecard-action`, `github/codeql-action/upload-sarif` | `scorecard.yaml` | no replacement in stakater/actions v0.1.0 | SA-9977 |
| `actions/checkout`, `actions/upload-artifact`, `step-security/harden-runner` | `scorecard.yaml` only | with `publish_results` the Scorecard API accepts results only from a job whose steps are on its approved list (ossf/scorecard-action README, "Workflow Restrictions"); a `stakater/actions` copy would get them rejected | SA-9977 |

Top-level `permissions` are unchanged (SA-9819 above). stakater/actions'
own rule, `permissions: {}` at the top, governs that repository's workflows;
its ADR-002 sets no permissions rule for callers.

## zizmor here

- Run offline (`--offline`): no GitHub token, and the result does not depend
  on the API. The online audits (impostor commits, known-vulnerable actions)
  do not run. ⚠️ Not covered until zizmor runs online somewhere, or Renovate's
  vulnerability alerts are relied on instead; decide in a later story.
- Default persona (`regular`). The `auditor` persona adds findings that are
  not fixed here: no `concurrency` on manual workflows, anonymous jobs, and
  secrets used outside a GitHub environment (the last needs a `publish`
  environment, `docs/setup.md` §3).
- An inline ignore needs a reason on the same line. Today there are three, for two reasons:

| Where | Audit | Why |
|---|---|---|
| `images.yaml`, `publish.yaml` (`uses: ./.github/workflows/build-certify.yaml`) | `self-repository` | zizmor asks for GitHub's newer `$/` syntax, which actionlint 1.7.12 rejects (rhysd/actionlint#711). Switch once actionlint parses it |
| `site.yaml` (`workflow_run`) | `dangerous-triggers` | Triggered only by `publish` on `main`, which never runs for a pull request; the site checks out `main` and uses no code or artifact of the triggering run |

## harden-runner: from audit to block

Audit first, block later (SA-9821). Each run's egress report is on the run's
summary page, linked from the harden-runner step. Once every job's endpoints
are known, a story switches each job to `egress-policy: block` with an
`allowed-endpoints` list. ⚠️ Not done: the build, smoke and scan jobs reach
many registries and upstream sources, so their lists need a few weeks of
audit data first.

## What a person must do

- **Require the check.** zizmor runs inside `make verify`, so requiring the
  `verify` status check on `main` (`docs/setup.md` §3) makes it required. That
  is a repository setting; a workflow cannot set it.
- **Code scanning** must be on for Scorecard's upload to show (it is free on a
  public repository).
