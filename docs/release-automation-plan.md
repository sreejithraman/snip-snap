# Release automation plan

## Goal

Give one maintainer a small release path which keeps secrets out of the public
repository:

- Pull requests run tests and unsigned builds.
- The latest app-changing state on protected `main` sends one build to internal
  TestFlight and publishes one public Mac beta.
- A manual stable action promotes that tested build without rebuilding it.

## Release flow

### Pull request

Push a PR normally. CI keeps the existing required check and selects work from
the PR changes since its merge base. Unrelated merges on `main` do not expand
its checks. Mac-only changes run Mac, shared package, and policy tests
without starting an iOS runner. Shared files in the Mac folders still run both
groups; a test checks these exceptions against Xcode target membership.
Shared, project, and unknown inputs, and the scripts the test jobs run, run both
test groups. iOS-only changes and the release, delivery and local tooling listed as skippable
in `scripts/ci-changes.rb` run only the policy checks on the Mac runner, and that
tooling skips iOS. Unlisted tooling runs both test groups. Package-test-only
changes skip iOS. Docs and release-feed changes need no Mac runners. The
selection job always runs the repository-wide tracked-input policy and
release-history checks, including for docs-only and feed-only PRs. The required gate rejects missing selections and
failed or canceled work, except a job that got no Mac from GitHub and has a
[local pass](agents/workflow.md#when-github-has-no-mac). Drafts skip both groups and
fail the gate. Manual CI runs both groups.

Do not load signing files or release secrets. Official Mac and TestFlight betas
start after merge to protected `main`, never from an unmerged PR.

### Main beta

Use two long-lived workflows. The candidate workflow has a path filter for app,
package, project, release-script, and build-setting changes. A docs-only merge
should not make a beta. The candidate is the only full verification run on
`main`; PR CI does not repeat on merge. The delivery workflow starts only after a candidate finishes
successfully on `main`. Changes to release workflows or PR CI also start a candidate.

Candidates never cancel each other, because GitHub can start back-to-back pushes
in either order. An older candidate stops itself, before or during its tests,
once a newer app change reaches `main`. Beta delivery
and stable promotion share one non-canceling publication queue. Neither can
interrupt an active delivery or replace a pending promotion. GitHub's
[`queue: max`](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)
keeps pending runs; stale beta candidates exit before signed work.

Before signed work, delivery requires its tested commit to be on `main` with no
later first-parent commit touching the watched release inputs. Docs and
published feed metadata may advance `main` without discarding that candidate.
A change followed by a revert still supersedes it. Passing this check marks
the delivery as started; later merges do not stop it. Both signed jobs then
require the source to remain on public `main`, using
`SNIP_SNAP_RELEASE_SOURCE_RELATION=on-main`. Local release commands default to
requiring the exact current tip.

For several merges in quick succession, intermediate candidates stop as stale.
The newest candidate tests all accumulated changes. When two candidates test the
same commit at once, such as a manual dispatch during its push candidate, the
second delivery skips the beta the first one shipped. A dispatch after a commit's
beta shipped still delivers it again. An active delivery finishes;
queued betas recheck freshness when they start. Notes include every unpublished
app change since the prior release tag, even when intermediate candidates were
skipped. Stable promotion waits its turn and preserves the exact tested files.

The workflows:

1. Test the full unsigned matrix once in the candidate workflow.
2. Check that the tested release inputs are still current, then validate the planned
   marketing version from `Config/release.json` against Xcode and published stable
   tags. Stop before either platform starts if the planned version is not newer
   than the latest stable release or the versions disagree.
3. Set the build number to the delivery workflow run number plus the migration
   offset, then build iOS and Mac from the same clean commit and number. Local
   release commands still test by default.
4. Upload iOS to internal TestFlight.
   A separate Linux job waits for that exact iOS version and build to finish processing,
   writes its English What to Test notes, then reads them back. Rerun failed jobs
   if notes fail; the successful upload job does not need to run again.
5. Sign and notarize the Mac app.
6. Create a GitHub prerelease such as `v0.5.0-beta.7`.
7. Add the Mac update to the Sparkle `beta` channel.
8. Update `snip-snap@beta` in the Homebrew tap.
9. Save the commit, candidate run and attempt, delivery run and first publishing
   attempt, number, checksums, Sparkle signature, Mac signing and notarization
   results, and TestFlight upload result as release evidence. Keep that asset
   unchanged. GitHub keeps later delivery rerun attempts and their job results
   on the same workflow run.

### Release notes

The prepare job runs on Linux, so it does not wait for a macOS runner. It writes
notes once from the tested commit and keeps them as a
workflow artifact for both platforms. Beta notes use changes since the nearest
earlier release tag. Stable notes include all changes since the previous stable
tag, rather than just the last beta's changes.

Notes use commit titles for changes to app source. Mac source changes appear in
the Mac list, iOS and Share extension changes in the iOS list, and shared source
changes in both. A title that names only Mac or iOS narrows shared changes to
that platform. Mac- and IOS-prefixed package files also stay with their platform;
localization edits alone do not add the other platform to an app change.
Tests, docs, and publishing commits without app changes do not become notes.
Keep app-change commit titles useful to users and name the platform when needed.

The generator omits version bumps, revert titles, and internal conventional
commit titles such as `ci:` or `test:`. Add a final `Release-Note: <sentence>`
commit trailer to supply user-facing wording, including a user-visible revert.
Use `Release-Note: none` to omit internal work. Stable notes read these directives
from commit trailers.

For beta notes, you can also put `Release-Note: <sentence>` in its own paragraph
in the PR description. Beta delivery uses the commit trailer first, then the
paragraph in the commit body, then the paragraph in the associated PR merged into
`main`. Platform selection still follows the changed paths and title.
Published notes remain unchanged.

GitHub release notes contain Mac and iOS sections. Sparkle embeds the Mac text
in the appcast, so the update window does not need to fetch a notes file.
TestFlight receives only the iOS text. Each release also saves separate
`-mac.txt` and `-ios.txt` files. The stable release attaches the iOS text and
links it in the workflow summary for the existing App Store handoff: paste it
into What's New when selecting the tested build. Stable promotion does not
submit App Store metadata or send a release for review.

Published notes live in `docs/releases/`. Stable promotion rebuilds
`docs/CHANGELOG.md` from the stable feed entries and their archived notes, then
commits it with the feed and notes. After promotion, the promoted version's beta
items and notes are pruned as [ADR 0011](adr/0011-version-and-release-policy.md)
describes. Beta delivery leaves the stable changelog
alone. The [changelog](CHANGELOG.md) links to each release's full notes; the
root README links to the changelog.

For local beta publishing, `SNIP_SNAP_RELEASE_NOTES_FILE` overrides the GitHub
text. The note generator accepts `SNIP_SNAP_MAC_RELEASE_NOTES_FILE` and
`SNIP_SNAP_IOS_RELEASE_NOTES_FILE` for authored platform text, including shorter
iOS notes when a stable release exceeds Apple's 4,000-character limit. Without
overrides, the script generates notes from the full release checkout. Retries
compare the files, GitHub body, and embedded Mac text with published notes and
stop on a mismatch; they do not rewrite release history.
TestFlight notes follow the same rule: fill missing or blank English notes,
reuse an exact match, and stop if nonempty published text differs.
To set TestFlight notes after a local upload, use the same Apple API key inputs
as `testflight.sh` and run:

```sh
/usr/bin/ruby scripts/testflight-notes.rb BUNDLE_ID VERSION BUILD_NUMBER IOS_NOTES_FILE
```

The helper changes only English TestFlight notes for that exact iOS build. It
does not change tester groups or submit a build for review.

Before an iOS upload or a new Mac prerelease, check the current stable version
again. A partial rerun must not reuse an old prepare decision after promotion.
Recovery of an existing matching Mac prerelease keeps its immutable files.

After changing release automation, follow the candidate started by its merge.
Dispatch on current `main` only if no current candidate exists. Reruns keep the
original source and scripts.

Rerunning a delivery keeps its build number and files. Rerunning a candidate
starts a new delivery run and therefore gets a new build number. That delivery
skips when the commit's beta shipped after the candidate run was first created;
dispatch on `main` to deliver the commit again.

Publish in that order. If a later step fails, keep the prior beta live and rerun
the failed job with the same build and files.

### Stable promotion

Start one manual workflow and enter a recorded beta's marketing version and
build number. When the generated iOS notes exceed 4,000 characters, supply
shorter App Store What's New text through the optional `ios_notes` input.
Use the same text if you dispatch promotion for the same build again. The workflow:

1. Check that the beta commit is on `main` and all expected checks passed.
2. Check every file against the saved checksum.
3. Select the existing TestFlight build for App Store release.
4. Create stable tag `vMAJOR.MINOR.PATCH` on the same commit.
5. Attach byte-for-byte copies of the tested Mac files to the stable GitHub
   release.
6. Move the existing Sparkle item from `beta` to the default channel.
7. Update the stable `snip-snap` cask with the same archive checksum.

Apple may still need a manual App Store review and release choice. The workflow
must stop with clear steps when Apple needs that choice.

After promotion, prepare a follow-up PR for the next planned marketing version
with `scripts/set-release.sh MAJOR.MINOR.PATCH`, unless `main` already targets a
newer version. Merge that PR before the next beta delivery. The promotion
workflow preserves the tested version; it does not advance `Config/release.json`.
Use the [project release skill](../.agents/skills/snip-snap-release/SKILL.md) to
carry promotion through this follow-up and to recover failed deliveries.

## Open-source boundary

Keep public defaults, unsigned builds, tests, and fake CloudKit checks in the
repository. Keep these values in one GitHub environment named `apple-release`:

- App Store Connect API key, key ID, and issuer ID;
- Apple signing certificates and their passwords;
- provisioning profiles and production IDs;
- `CLOUDKIT_WEB_API_TOKEN`, the Production CloudKit Web Services client token
  configured for the HTTPS redirect `https://snip-snap.invalid/cloud`. The two
  shipped apps contain this client identifier. Each user signs in with Apple
  separately to grant access to their private database.
- notarization credentials;
- Sparkle signing key;
- Homebrew tap write token.

Restrict the environment to protected `main`. Do not require a reviewer while
there is one maintainer. GitHub masks secrets, but scripts must also avoid
printing them. Fork pull requests must never receive this environment.

## Implementation

The repo implements all nine items above.

Do not add a release service, bot account, daily schedule, deployment reviewer,
or automatic issue creation. GitHub Actions logs and reruns are enough for this
project now.

## Done when

- A clean checkout can run all normal checks without secrets.
- A fork cannot read or use maintainer release values.
- The latest app-changing `main` state can make matching iOS and Mac betas.
- A retry does not create another build number or change files.
- Stable promotion uses the exact files users tested.
- Stable and beta Sparkle feeds and Homebrew casks update without crossing.
