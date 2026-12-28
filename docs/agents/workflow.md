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

## Sparing GitHub's Macs

GitHub runs at most five Mac jobs at once and sometimes gives a job no Mac at all.

- Keep a PR in draft while you iterate, and test locally. Drafts skip the Mac and
  iOS jobs, so the required check fails until the PR is ready and they have run.
- Mark at most two PRs ready at a time.
- Run benchmarks and throwaway measurements on a local Mac, never in GitHub Actions.

When GitHub loses a Mac job, [restart.yml](../../.github/workflows/restart.yml)
starts it again once per CI run, if nothing else in the run failed. If it is lost
again, the repository owner can record a local pass:

```sh
scripts/record-local-pass.rb PR --simulator UDID --simulator-set PATH
```

It runs the groups the PR still needs on the exact merge commit CI tests, records
each full pass there as a commit status, and restarts the required check. Name
`mac`, `policy` or `ios` to run only those. The iOS group needs an iPhone 18 Pro;
[lease one](../ios-testing.md#run-the-ios-test-gate-on-a-lease) on a shared Mac.
The PR's code runs as you, so the script refuses forks. The required check accepts
a record only from the owner and only for that commit. If GitHub ran the job on a Mac
in any CI run of the same head, and it failed or was stopped, no record counts until
the next push. A local test failure replaces an earlier local pass.

The recorder needs an App Store copy of Xcode with the major version CI pins, at that
version or later. It may be newer than CI's; the beta candidate then checks the merged
change on CI's own version.

A local Mac run skips the tests that need a key window, because they take the
keyboard. The record counts them as skipped. They next run on GitHub in the beta
candidate after merge.

## Review and delivery

The default standalone PR target and review base is `main` (`origin/main`
locally). A dependent PR targets its intended parent branch.

The required gate, `Tests and iOS compile check`, requires the path-selection
job and each selected Mac/shared or iOS test job in [ci.yml](../../.github/workflows/ci.yml),
or a [local pass](#sparing-githubs-macs) for a job that got no Mac.

Merges into `main` that affect the watched paths in
[beta-candidate.yml](../../.github/workflows/beta-candidate.yml) start the beta
candidate pipeline. The [release ADR](../adr/0011-version-and-release-policy.md)
defines the source, versioning, and promotion policy.
