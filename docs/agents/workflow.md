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

The repository owner can run a PR's checks locally and record the pass on GitHub:

```sh
scripts/record-local-pass.rb PR
```

Record the pass while the PR is still a draft. Once it is ready, CI finds the
record and asks for no Mac. The record is for the exact merge that CI tests, so a
newer commit on the PR or its base needs a new one; without it, GitHub runs the job.
A ready PR that got no Mac can use a record too.

A local run leaves out the few Mac tests that need a key window, because they take
the keyboard. The record says how many. Beta candidate runs them after the merge, so
wait for GitHub's Mac if a PR changes what they cover. If GitHub never ran them for a
commit, a [beta built locally](../testflight-setup.md#when-github-has-no-mac-for-the-ios-beta)
goes out without them.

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
