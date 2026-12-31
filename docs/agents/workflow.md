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
merge until those have run, on GitHub or on the owner's machine.

If a ready PR still gets no Mac, the repository owner can run its checks locally
and record the pass on GitHub:

```sh
scripts/record-local-pass.rb PR
```

For the iOS tests and the policy checks, record the pass while the PR is still a
draft. Once it is ready, CI finds the record and asks for no Mac. The record is for
the exact merge that CI tests, so a newer commit on the PR or its base needs a new
one; without it, GitHub runs the job. The Mac tests always go to GitHub first,
because a local run leaves out those that need a key window.

On Linux, the iOS tests can run on a booted iPhone 18 Pro of
[x86Sim](https://github.com/x86sim/x86sim) instead:

```sh
scripts/record-local-pass.rb PR --x86sim DEVICE
```

x86Sim is not Apple's Simulator. Beta candidate runs every test again on GitHub's
Macs after the merge.

Review the PR first, because its code runs on your computer. A failure on GitHub's
Macs still needs a fix and a new push.

## Review and delivery

The default standalone PR target and review base is `main` (`origin/main`
locally). A dependent PR targets its intended parent branch.

The required gate, `Tests and iOS compile check`, requires the path-selection
job and each selected Mac/shared or iOS test job in [ci.yml](../../.github/workflows/ci.yml),
or a [local pass](#when-github-has-no-mac) that may replace it.

Merges into `main` that affect the watched paths in
[beta-candidate.yml](../../.github/workflows/beta-candidate.yml) start the beta
candidate pipeline. The [release ADR](../adr/0011-version-and-release-policy.md)
defines the source, versioning, and promotion policy.
