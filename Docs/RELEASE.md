# Bitkit iOS Release Process

## Overview

The release process has two paths:
- **Automated**: Run `/release` command (Claude Code or Cursor) to handle version bump, branch, PR, tag, and draft release.
- **Manual**: Follow the steps below.

Use Xcode Organizer to archive each candidate and upload it to TestFlight.

---

## 1. Create the Release Branch

For **minor** and **major** releases, branch off `master`:

```bash
git checkout master
git pull origin master
git checkout -b release-2.0.7
```

For **patch** releases, you may branch from `master` or from the tag of the previous published GitHub release if only specific fixes are needed. Set `previous_release_tag` to that release’s actual tag:

```bash
# Use the tag from the previous published GitHub release
git fetch origin
git checkout "$previous_release_tag"
git checkout -b release-2.0.7

# Cherry-pick the specific fixes needed
git cherry-pick -S <commit-hash-1> <commit-hash-2> ...
```

When branching from a tag, only the cherry-picked commits will be included. The PR to `master` will still be created so version bumps and patches are merged back after release.

### Finalize Changelog

Collect pending changelog fragments after the release branch contains all release commits.

For minor and major releases, and patch releases from `master`:

```bash
scripts/collect-changelog.sh --target next
```

For hotfix releases from a previous tag:

```bash
scripts/collect-changelog.sh --target hotfix
```

Then finalize `CHANGELOG.md` by converting `## [Unreleased]` into `## [2.0.7] - YYYY-MM-DD`, inserting a fresh empty `## [Unreleased]` section above it, and updating the compare links.

### Bump Version

Increment `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Bitkit.xcodeproj/project.pbxproj`.

Build numbers are kept in sync between Android and iOS. They may be incremented multiple times per release if issues are patched during testing.

Using sed, update the app, notification extension and widget. Verify Debug and Release for each shipping target and preserve the test target values.

```bash
# Replace old build number (e.g. 180) with new (e.g. 181)
sed -i '' 's/CURRENT_PROJECT_VERSION = 180;/CURRENT_PROJECT_VERSION = 181;/g' Bitkit.xcodeproj/project.pbxproj

# Replace old marketing version (e.g. 2.0.6) with new (e.g. 2.0.7)
sed -i '' 's/MARKETING_VERSION = 2.0.6;/MARKETING_VERSION = 2.0.7;/g' Bitkit.xcodeproj/project.pbxproj
```

Commit and push:

```bash
git add Bitkit.xcodeproj/project.pbxproj
git add CHANGELOG.md changelog.d
git commit -S -m "chore: version 2.0.7" &&
  git verify-commit HEAD &&
  git push -u origin release-2.0.7
```

### Create PR

Create a PR ready for review from `release-2.0.7` targeting `master` with title `chore: bump version 2.0.7`. Verify that the new PR is ready so PR checks start. Preserve the review status of an existing PR when resuming. Keep the PR open until the release is live.

### Tag the Candidate and Create the GitHub Draft

Create a signed `vX.Y.Z-rc1` tag on the candidate commit:

```bash
git tag -s v2.0.7-rc1 -m "v2.0.7-rc1" &&
  git tag -v v2.0.7-rc1 &&
  git push origin refs/tags/v2.0.7-rc1
```

If the signed RC tag exists only locally after an interrupted push, verify its signature and commit, then push the same tag. Follow the [draft preparation procedure](../.agents/commands/release.md#5-tag-the-candidate-and-prepare-the-github-draft) to use the signed RC’s versioned changelog, create or update the draft, and verify its body and current URL. If the version section is missing or empty, defer the draft and store copy and continue candidate verification.

### Generate Store Release Notes

Use the [store-note procedure](../.agents/commands/release.md#6-generate-store-release-notes) to write and review the locale-labelled copy from the tagged changelog, then synchronize the approved English summary to the draft. Apply the shared [store release-note checks](https://github.com/synonymdev/bitkit/blob/master/docs/store-release-notes.md) before generating notes and again before submission. Record the guide revision, policy check date and language/sync results in `.ai/store-notes-check-{version}.md`. Verify the saved notes in each live App Store Connect locale in step 4.

---

## 2. Build and Upload to TestFlight

Before archiving, make sure the Breez API key is available (ask the team for the key). Either store it in the macOS keychain item `BREEZ_API_KEY` (copy the key, then run `printf 'add-generic-password -U -a %s -s BREEZ_API_KEY -w %s\n' "$USER" "$(pbpaste)" | security -i && pbcopy </dev/null`, which passes it on stdin so it never shows in a process list; the bare `-w` prompt keeps only 128 characters), or create `Secrets.xcconfig` at the repo root with `BREEZ_API_KEY` set (copy `Secrets.xcconfig.template`). A non-empty build setting wins over the keychain item. Release builds fail at the start without either, a blank or locked keychain item included, and every build fails when a set key is not a complete certificate, so Spark can't ship switched off.

Check out the tagged candidate commit before opening Xcode.

1. Open `Bitkit.xcodeproj` in Xcode
2. Select **Any iOS Device (arm64)** from the target dropdown
3. **Product -> Archive** (wait for the build to complete)
4. In the Archives window, select the new archive and click **Distribute App**
5. Choose **Custom → App Store Connect**, clear **Manage version and build number**, and upload
6. After upload completes, go to [App Store Connect](https://appstoreconnect.apple.com/)
7. Select **Bitkit** app -> **TestFlight**
8. Once the build is processed and ready, set compliance:
   - Encryption: **"Standard encryption algorithms instead of, or in addition to, using or accessing the encryption within Apple's operating system"**
   - Distribute in France: **Yes**

Verify the uploaded version and build number against the RC record and confirm the build is available to testers.

---

## 3. QA

Test the build on TestFlight. Follow the [automated verification step](../.agents/commands/release.md#5a-run-and-report-automated-verification-for-each-rc) for each candidate and record the results on the release PR.

### Patching Issues During QA

Commit the fix and the incremented `CURRENT_PROJECT_VERSION` for the new build. Verify the signed commit and push the release branch to origin so the release PR includes the fixes before you tag the candidate. Use the next unused signed RC tag for that commit, for example `v2.0.7-rc2`. Repeat only the tag creation, signature verification and tag push commands from RC1. Preserve the previous candidate tags. Follow the [draft preparation procedure](../.agents/commands/release.md#5-tag-the-candidate-and-prepare-the-github-draft) to reuse or create the draft for the new RC and verify the tag, changelog and URL. Archive in Xcode, upload to TestFlight, and record the new tag, commit and build number before testing it.

### Promote the Approved Candidate

After QA approves a build, create and push the signed final tag on the exact RC commit. For example, with RC4 approved:

```bash
git tag -s v2.0.7 'v2.0.7-rc4^{commit}' -m "v2.0.7" &&
  git tag -v v2.0.7 &&
  git push origin refs/tags/v2.0.7
```

If the final tag already exists, verify its signature and confirm that it points to the approved commit. Stop on a mismatch and preserve the existing tag. If the verified final tag exists only locally after an interrupted push, push it before editing the draft. Follow the [promotion procedure](../.agents/commands/release.md#8-promote-the-candidate-and-publish-after-store-rollout) to verify the final tag, reconcile the draft with the approved candidate and read it back before submission.

---

## 4. Submit for App Store Review

Use the [shared store-note preflight](https://github.com/synonymdev/bitkit/blob/master/docs/store-release-notes.md) for each submission or resubmission.

1. Open [App Store Connect](https://appstoreconnect.apple.com/) and go to **Apps** → **Bitkit** → **Distribution**.
2. Open the intended version. Use **+** if the version does not exist yet.
3. Reconcile the live **What’s New** locale fields with the approved locale-labelled copy. Paste each matching paragraph, select the exact TestFlight build that passed QA, choose **Manually release this version**, and save.
4. Reopen every saved locale field and compare it with its approved paragraph. Check any other edited listing metadata for platform references, synchronize approved copies and resolve content or policy gaps. Record the per-locale readback, selected build and release policy.
5. Select **Submit for Review** once all checks are complete.

---

## 5. Release Once Approved

Apple emails when the review is approved (usually less than a day).

1. Announce in the team channel that the release is approved and will go live unless there are objections
2. Log in to [App Store Connect](https://appstoreconnect.apple.com/) and release the version

---

## 6. Post-Release

1. **Merge the release branch** into `master` via the open PR (includes all patches and version bumps)
2. After the approved builds are live on all public stores in scope, follow the [promotion procedure](../.agents/commands/release.md#8-promote-the-candidate-and-publish-after-store-rollout) to recover the draft if needed and read back its approved changelog and English Store Release Notes. **Publish** only after that live readback passes.
3. **Update the shared v2 manifest** using the [Bitkit updater workflow](https://github.com/synonymdev/bitkit/blob/master/.claude/commands/updater.md). For 3.3.0, publish v2 before rollout and freeze the legacy feeds only after both stores are live.

---

## Automation

The `/release` command (available in Claude Code and Cursor via `.claude/commands/release.md` / `.cursor/commands/release.md`) automates steps 1 through draft release creation:

1. Reads current version from `project.pbxproj`
2. Prompts for the new version (patch/minor/major)
3. Creates the release branch and collects changelog fragments
4. Bumps version
5. Commits, pushes, and creates the version bump PR
6. Creates the RC tag and draft GitHub release

Archive and upload in Xcode Organizer, then use the QA, promotion and publication steps above.
