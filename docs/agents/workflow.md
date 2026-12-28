# Project workflow

Run commands from the repository root. [Build and signing setup](../building.md)
owns the commands, prerequisites, optional signing, and device setup.

## Checks and app access

- For contributor builds and tests, follow [Build and test](../building.md#build-and-test).
  That section also owns iOS UI-check selection and cadence.
- For optional Cloud Dev or physical-device checks, follow
  [Cloud Dev and physical-device builds](../building.md#cloud-dev-and-physical-device-builds).
- For release acceptance, use the [release checklist](../release-checklist.md).

The Mac delivery adapter is exposed by `scripts/run.sh describe --json` for
`show-me`. It starts and verifies this worktree's isolated Dev app.

## When GitHub has no Mac

GitHub sometimes gives a Mac job no machine. Ask for as few as you can: keep a PR
in draft while you iterate, mark at most two ready at a time, and run benchmarks
locally. Drafts skip the Mac and iOS jobs and, unless they only change docs, can't
merge until those have run.

If a ready PR still gets no Mac, the repository owner can run its checks locally
and record the pass on GitHub:

```sh
scripts/record-local-pass.rb PR
```

Review the PR first, because its code runs on your computer. A failure on GitHub's
Macs still needs a fix and a new push.

## Review and delivery

The default standalone PR target and review base is `main` (`origin/main`
locally). A dependent PR targets its intended parent branch.

The required gate, `Tests and iOS compile check`, requires the path-selection
job and each selected Mac/shared or iOS test job in [ci.yml](../../.github/workflows/ci.yml),
or a [local pass](#when-github-has-no-mac) for a job that got no Mac.

Merges into `main` that affect the watched paths in
[beta-candidate.yml](../../.github/workflows/beta-candidate.yml) start the beta
candidate pipeline. The [release ADR](../adr/0011-version-and-release-policy.md)
defines the source, versioning, and promotion policy.
