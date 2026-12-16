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

Using sed (only updates the app and notification extension targets; test targets use different values and are unaffected):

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

Create a PR from `release-2.0.7` targeting `master` with title `chore: bump version 2.0.7`. This PR stays open during QA and is merged post-release.

### Tag the Candidate and Create the GitHub Draft

Create a signed `vX.Y.Z-rc1` tag on the candidate commit. Get `previous_release_tag` from the previous published GitHub release before generating notes. An older release may still point to its RC tag.

```bash
git tag -s v2.0.7-rc1 -m "v2.0.7-rc1" &&
  git tag -v v2.0.7-rc1 &&
  git push origin refs/tags/v2.0.7-rc1 &&
  gh release create v2.0.7-rc1 \
    --title "v2.0.7" \
    --draft \
    --verify-tag \
    --generate-notes \
    --notes-start-tag "$previous_release_tag"
```

If the signed RC tag exists only locally after an interrupted push, verify its signature and commit, and push it before creating the draft. Share the draft link for release-note review.

### Generate Store Release Notes

Write a concise user-facing summary (2-3 sentences) based on the auto-generated changelog. Translate into English, French, Spanish, Portuguese, and German. Save to `.ai/release-notes-{version}.md`:

```markdown
# Release Notes v2.0.7

## English
Summary of changes for end users.

## French
Résumé des modifications pour les utilisateurs.

## Spanish
Resumen de cambios para los usuarios.

## Portuguese
Resumo das alterações para os utilizadores.

## German
Zusammenfassung der Änderungen für Endnutzer.
```

Share this file for review. Keep the approved English summary in the GitHub draft’s `Store Release Notes` section, replacing that section when it already exists and preserving the changelog.

Apply the shared [store release-note checks](https://github.com/synonymdev/bitkit/blob/master/docs/store-release-notes.md) before generating/translating notes and again before submission. Record the guide revision, policy check date and language/sync results in `.ai/store-notes-check-{version}.md`. These translated notes are later pasted into App Store Connect when submitting for review (step 4).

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

Commit the fix and the incremented `CURRENT_PROJECT_VERSION` for the new build. Verify the signed commit and push the release branch to origin so the release PR includes the fixes before you tag the candidate. Use the next unused signed RC tag for that commit, for example `v2.0.7-rc2`. Repeat only the tag creation, signature verification and tag push commands from RC1. Preserve the previous candidate tags. Edit the existing GitHub draft to use the new RC tag, keep the approved store notes and refresh the changelog. Archive in Xcode, upload to TestFlight, and record the new tag, commit and build number before testing it.

### Promote the Approved Candidate

After QA approves a build, create and push the signed final tag on the exact RC commit. For example, with RC4 approved:

```bash
git tag -s v2.0.7 'v2.0.7-rc4^{commit}' -m "v2.0.7" &&
  git tag -v v2.0.7 &&
  git push origin refs/tags/v2.0.7
```

If the final tag already exists, verify its signature and confirm that it points to the approved commit. Stop on a mismatch and preserve the existing tag. If the verified final tag exists only locally after an interrupted push, push it before editing the draft. Confirm the remote final tag resolves to the approved RC commit. Edit the existing GitHub release to use the final tag, clear **Set as a pre-release** if selected, and **save as a draft**. Keep the approved release notes and assets.

---

## 4. Submit for App Store Review

Before submission or resubmission, complete the [shared store-note preflight](https://github.com/synonymdev/bitkit/blob/master/docs/store-release-notes.md): reopen and verify every saved locale against the approved notes, inspect other public listing metadata for platform references, synchronize the local/Drive/GitHub copies, and resolve pending content or policy questions. Record the actual readback and selected build/release policy; a generated draft alone does not complete this check.

1. Go to [App Store Connect](https://appstoreconnect.apple.com/) -> **Apps** -> **Bitkit** -> **Distribution** tab
2. Click **+** (top left) to create a new version (e.g. 2.0.7)
3. Paste translated release notes from `.ai/release-notes-{version}.md` into **"What's new in this version"** for each language
4. Under **Build**, select the exact TestFlight build that passed QA
5. Confirm **"Manually release this version"** is selected at the bottom
6. **Submit for Review**

---

## 5. Release Once Approved

Apple emails when the review is approved (usually less than a day).

1. Announce in the team channel that the release is approved and will go live unless there are objections
2. Log in to [App Store Connect](https://appstoreconnect.apple.com/) and release the version

---

## 6. Post-Release

1. **Merge the release branch** into `master` via the open PR (includes all patches and version bumps)
2. **Publish** the GitHub draft after the approved builds are live on all public stores in scope
3. **Update the in-app updater**: [bitkit/releases/tag/updater](https://github.com/synonymdev/bitkit/releases/tag/updater)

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
