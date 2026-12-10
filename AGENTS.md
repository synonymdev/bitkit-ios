# AGENTS.md

This file provides guidance to Codex, Claude Code, and Cursor when working with code in this repository.

This file is symlinked for cross-agents compatibility to the following paths:
- `CLAUDE.md`

## Agent Commands

Durable shared agent command specs live in `.agents/commands/`. For PR creation, follow `.agents/commands/pr.md`; `.claude/commands` is a compatibility symlink and Cursor command entries under `.cursor/commands/` resolve to the same files.

Agent skills live in `.agents/skills/`, with `.claude/skills` as a compatibility symlink. For running a dev build on Spark's regtest, follow `.agents/skills/spark-regtest/SKILL.md`; for a regtest Lightning channel to bitkit-docker's LND, `.agents/skills/manual-channel/SKILL.md`; for reading a Spark emergency exit's state, `.agents/skills/spark-exit/SKILL.md`.

## Agent workflow

### Verification

- For code changes, build and run the unit suite before reporting completion or the final PR
  creation/update/push. Use the test selection in `.github/workflows/unit-tests.yml` to separate unit
  tests from integration tests; use an available concrete simulator. A successful test invocation
  also builds its targets; build separately when changed targets are not covered by that invocation.
- For Swift changes, run SwiftFormat in lint mode on the changed Swift files using `.swiftformat`.
  For translation changes, also run `node scripts/validate-translations.js`.
- Run the relevant integration tests when changing their covered behavior, using the prerequisites
  and test selection in `.github/workflows/integration-tests.yml`. Do not treat skipped tests as
  evidence that the behavior passed.
- Batch validation after a coherent change set. Use targeted checks during development and rerun the
  narrowest checks that prove a validation fix; broaden the rerun when production changes affect
  other behavior.
- Fix relevant local check failures caused by the change and rerun the affected checks before
  reporting work as complete, asking the user to run those checks, pushing, or creating/updating a PR.
- If a check is blocked by missing prerequisites or fails for an unrelated reason, investigate and
  report the command, cause, and remaining verification. Do not mark blocked, skipped, or unrun
  checks as passed or describe validation as complete.
- For user-visible changes, run the relevant journeys when their prerequisites are available; report
  any missing prerequisites and untested flows explicitly.
- In the final handoff, report the commands run and their results, including failures and blockers.
  Documentation-only changes need documentation checks such as `git diff --check` and validation of
  changed references, not an application build or device run.

### Device-test setup

When requesting journeys or manual device tests, give the reviewer enough setup instructions to
reproduce their required environment. Under `#### Setup` in PR QA Notes, provide executable steps
or a reproducible shared recipe and describe PR-specific deviations. Include only relevant details:
service/library versions or pinned revisions, staging versus local backend/network, configuration
and flags, prerequisites, fixture accounts/identities, preparation and reset steps. For a recipe on
a branch, record its resolved commit. Do not assume a required Shop/Marketplace, Pubky Ring,
homeserver or library version is available in standard staging; state how to obtain/configure the
compatible version, or identify the missing prerequisite. Keep setup proportional to the requested
cases; documentation-only/no-runtime changes can use `N/A — no device testing required.` with the
reason. Preserve existing authored QA notes when updating a description.

### Stable QA case IDs

Assign explicit IDs to PR QA cases: manual tests `1.`, `2.`, etc., sub-cases `2a`,
`2b`, and journeys `J1`, `J2`, etc. IDs are scoped to the PR and remain fixed once
it is open, including while in draft. Use literal labels inside task-list items
(for example `- [ ] 1. ...` and `- [ ] J1: new ...`), not automatically renumbered
ordered lists.

When updating the description, preserve IDs for the same cases even if their order
changes. Append new IDs after the highest previously assigned ID in that category;
do not fill gaps or reuse removed IDs. Record retired IDs and why the cases were
removed, without leaving them as runnable unchecked tasks. A replacement testing a
different behavior gets a new ID; clarify edits to an existing case so earlier
results are not treated as evidence for changed expectations. Adding or renaming
an ID is not execution evidence. `N/A` sections do not need IDs.

Reviews, author Evidence/Gaps notes and test reports should refer to these IDs,
together with the tested revision and relevant environment. Preserve historical
results at their original revisions; an unchanged ID does not make a result fresh.

### Author verification

Authors are strongly encouraged to run the tests they ask reviewers to perform before requesting
review. In PR QA Notes, briefly record what was verified, on which app commit/build and environment,
the observed results, and supporting evidence where useful. For anything not verified, identify the
affected cases, why they were not run, and any missing prerequisites. Report failures honestly;
partial verification must not be presented as a complete pass. This recommendation complements
mandatory checks above and does not make them optional. For documentation-only changes, report
documentation checks and a justified runtime `N/A`.

### Draft status and review readiness

Open work-in-progress PRs as drafts. Mark ready for review only when the change is ready after
applicable verification; draft status does not waive the checks above. For an already-ready PR,
do not cycle draft/ready merely to suppress automated reviews while addressing feedback. Returning
to ready can trigger an additional review even when an ordinary push to a ready PR would not;
check the configured review triggers. Return to draft when the change is no longer ready for review
or the user requests it. Preserve an explicit request to keep a PR draft; a description update
alone must not undraft it.

AI PR reviewers should check the current draft status before starting and before publishing a
review, skip drafts, and wait until ready for review. This does not prevent author-requested local
validation or an independent pre-publication review of a frozen local candidate.

Draft is a readiness signal, not a guarantee that every automation stops. The manually dispatched
`.github/workflows/claude-code-review.yml` has no workflow-level draft guard, and its comment
minimization step runs before the review plugin. A hard skip before those steps needs a separate
workflow change; external reviewers also need to honor draft status in their own configuration.

### Independent review (recommended)

Before marking a PR ready for human review, preferably run an independent review using a subagent
with fresh context. Give the reviewer the requirements, scope, acceptance criteria, applicable
repository guidelines, and base/head revisions (or the working-tree diff for uncommitted changes).
Include intentional platform differences, but do not pass the implementation conversation or its
justification of the solution. The reviewer should inspect the diff, callers, and surrounding code
independently. Address actionable findings and recheck the affected changes.

The reviewer may use the same model as the implementation agent. A separate context is the
recommendation; using a different model is not required. If subagents are unavailable, use a separate
review session when practical. Do not describe a self-review as an independent review.

### Resolving model metadata

Resolve the actual model and reasoning effort for each contributing session before writing a review
footer or updating Models used. This applies to any agent, model provider or runner. Missing values
in the prompt or a reviewer's reply do not establish that metadata is unavailable.

- Check authoritative metadata tied to the actual execution: the host's run/session details,
  provider response metadata, a recorded reviewer invocation, or structured execution logs. Use
  whichever sources the environment exposes; no particular product, file path or log schema is
  required. A configuration default or requested model alias alone does not prove what ran.
- Match records to the contributing run/session and relevant turns using their recorded identity,
  timestamps and parent/reviewer linkage where available. Record the reported model identifier and
  reasoning setting for that work. Do not apply current settings retroactively; list each distinct
  model/effort pair when they changed across contributing turns.
- Ask independent reviewers/subagents to include their own model, reasoning effort and the metadata
  source in their internal handoff. If a reply omits metadata or reports a fallback, the parent
  should check accessible records for that reviewer before final reporting. Do not assume the
  reviewer used the parent's or implementation agent's model or effort. A self-reported model
  identity without supporting run metadata is not verification.
- Read only the identifiers, linkage, timestamps, model and effort needed for this lookup. Do not
  dump session logs, prompts, private reasoning, credentials or unrelated sessions into outputs.
- Use `Unknown` only when the value is absent from relevant accessible records, or those records
  cannot be located/read. Use `Not exposed` for reasoning only after checking the available sources
  and establishing that they do not expose a setting. Add a brief metadata note explaining the
  missing field or unavailable source; do not claim values are unexposed merely because the prompt
  did not supply them. Never infer identity/effort from a tool name or invent a value to avoid a
  fallback. This lookup does not require new access permissions or exposing private records.
- Preserve verified historical pairs. Replace an earlier fallback only when records establish the
  model/effort for that earlier work; otherwise keep it and add newly verified pairs separately.

### Review summary metadata

AI reviewers should end each review summary with `Reviewer model: <model name>` and
`Reasoning effort: <effort>` on separate lines, including reviews with no findings. Include this
footer once per review, not on each inline comment. It describes that review round and complements
the PR's Models used section; it is informational, not an approval or quality claim.

Use the model and effort actually used for the review, following Resolving model metadata above,
including its lookup and fallback-note requirements. Never copy the implementation model or infer
settings from tool names. If multiple model/effort combinations contributed, list each pair in the
footer. Unassisted human
reviews do not need it; AI-assisted human reviews should identify the AI model and effort used.

### PR relationships

Use optional `Twin:`, `Companion:`, and `Dependency:` lines for confirmed related PRs, following
`.agents/commands/pr.md`. A twin is the matching change in the other native Bitkit app; a companion
is related coordinated work such as E2E coverage; a dependency is a prerequisite. Omit absent
relationships and use repository-qualified PR references so cross-repository numbers are unambiguous.

### Source line

Record where each issue and PR came from, so the team can count how work is found. Every issue,
and every PR that closes no issue, ends its reference block at the top of the body with one line:
`Source: <kind>, <origin>`. It comes after any `Twin:`, `Companion:` and `Dependency:` lines. A PR that closes an issue inherits that issue's source and adds no line.

- `<kind>` is one of:
  - `review`: a finding in a PR review
  - `qa`: a QA run or report
  - `user`: a user report (Telegram, support, a store review)
  - `team`: a Slack thread or a teammate's request
  - `self`: found while working on something else
- `<origin>` is exactly one item: the URL of the review comment, QA report, user message, Slack
  thread, or the PR or issue it was found in. Use `@handle` only for a teammate's request with no
  thread to link. Who wrote the linked comment shows whether a person or an AI reviewer found it,
  so add no separate flag.
- Example: `Source: review, https://github.com/synonymdev/bitkit-ios/pull/1438#discussion_r4706928853`
- Keep it neutral: no private tool, machine or session names.

### Models used

Include `### Models used` in the PR body with `Planning/scoping`, `Implementation`, and a single
`Review` entry. Record the model names reported by the tools as work proceeds, including subagent
reviews. For each phase, list each distinct model/effort pair once, separated by commas; repeated
reviews with the same pair do not add entries. The same model may appear in all three phases.
Do not add per-round model rows. Optionally add `Review rounds: N` when the number of completed
review passes is known; omit the count when unknown and do not count parallel reviewers as rounds.

Record reasoning effort alongside each model as `` `model-name` (reasoning: `medium`) ``. Follow
Resolving model metadata above before using `Unknown` or `reasoning: Not exposed`, and include its
brief metadata note when a fallback remains. Do not infer effort from the model name or apply the
current setting to earlier work. Preserve all known model/effort pairs when
updating the section; collapse older per-round rows into the single Review entry.

This section is informational, not a quality score, verification result, or approval requirement.
Use `Not used` when a phase had no AI involvement and `Unknown` when the model was not recorded;
never infer a model from a tool name. If no review occurred, write `Review: Not performed`.
`Not used` and `Not performed` need no reasoning value. See `.agents/commands/pr.md` for formatting.

### Release topics

A planned release's topic (for example `Spark`) is its GitHub milestone's description; read it before triaging, planning or cutting a release.

### Review Findings

When addressing review feedback on any PR, release PRs included, PR babysitters and the author's agent keep the PR in scope:
- Fix in the PR only critical and HIGH findings and reachable correctness bugs. MEDIUM findings are a judgment call.
- PR babysitters re-triage each LOW or non-blocking finding. If it is still LOW and not a reachable correctness bug, they defer it and leave the code unchanged: file an issue in the next release's milestone, add an Out of Scope bullet linking the issue and the thread (see `.agents/commands/pr.md`), reply in the thread `out of scope: tracked in #N, because …`, and resolve it.

## Project Overview

Bitkit iOS is a native Swift implementation of a Bitcoin and Lightning Network wallet. This is a work-in-progress repository that is **NOT** the live production app. The production app uses React Native and is at github.com/synonymdev/bitkit.

This app integrates with:
- **LDK Node** (Lightning Development Kit) for Lightning Network functionality
- **BitkitCore** (Rust-based core library) for Bitcoin operations
- **Electrum/Esplora** for blockchain data
- **Spark** (Breez SDK) for the Spending balance (see `Docs/Spark.md` and `Docs/SparkExit.md`). Blocktank no longer opens channels; the app makes no order or CJIT request and only reads the orders saved on the device. Fee rates still come from Blocktank

## Prerequisites

- The **`xcodebuildmcp` CLI and its simulator UI automation** are required, not recommended: they are
  how an agent drives a running simulator, so without them the journeys under `journeys/` cannot run
  and a PR's QA contract cannot be checked. Install the CLI as in the Agent CLI section below.

## Build & Development Commands

### Agent CLI (XcodeBuildMCP)

Agents drive the simulator with the `xcodebuildmcp` CLI rather than raw `xcodebuild`, `xcrun`, and
`simctl`. It wraps the same toolchain, parses build output, and adds simulator UI automation (AXe is
bundled — no separate install).

```bash
# Install
brew tap getsentry/xcodebuildmcp && brew install xcodebuildmcp

# Discover commands and arguments — do not memorize tool lists
xcodebuildmcp --help
xcodebuildmcp <workflow> --help
xcodebuildmcp <workflow> <tool> --help
```

Project defaults live in `.xcodebuildmcp/config.yaml`. It is gitignored because the CLI materializes a
machine-local simulator UDID into it. Generate it with `xcodebuildmcp setup` (interactive), or write it by hand:

```yaml
schemaVersion: 1
sessionDefaults:
  projectPath: Bitkit.xcodeproj
  scheme: Bitkit
  configuration: Debug
  simulatorName: iPhone 17
setupPreferences:
  platforms: [iOS]
```

With defaults set, most commands need no flags:

```bash
xcodebuildmcp simulator build-and-run   # build, install, launch, capture logs (preferred for run intent)
xcodebuildmcp simulator test
xcodebuildmcp simulator snapshot-ui     # semantic UI snapshot with elementRefs for tap/type-text
xcodebuildmcp purge --report            # scratch storage lives in ~/Library/Developer/XcodeBuildMCP
```

**Notes:**
- There is no standalone `.xcworkspace` here. Use `--project-path Bitkit.xcodeproj`, not `--workspace-path`.
  The `-workspace Bitkit.xcodeproj/project.xcworkspace` form in the sections below applies to raw `xcodebuild` only.
- Pass build settings and compilation conditions through `--extra-args`, e.g. for an E2E build:
  `--extra-args "SWIFT_ACTIVE_COMPILATION_CONDITIONS=\$(inherited) E2E_BUILD"`.
- `ARCHS` is already pinned to `arm64` in the project, so the arm64-only Rust xcframeworks build fine as long
  as a concrete simulator is targeted (`--simulator-name` / `--simulator-id`), never a generic destination.

### Building
```bash
# Standard build - Open Bitkit.xcodeproj in Xcode and build

# E2E test build (uses local Electrum backend by default)
xcodebuild -workspace Bitkit.xcodeproj/project.xcworkspace \
  -scheme Bitkit \
  -configuration Debug \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) E2E_BUILD' \
  build

# E2E test build with network Electrum and regtest (Info.plist build setting)
E2E_BACKEND=network E2E_NETWORK=regtest \
  xcodebuild -workspace Bitkit.xcodeproj/project.xcworkspace \
  -scheme Bitkit \
  -configuration Debug \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) E2E_BUILD' \
  build
```

### Running on Physical Device

**From Terminal:**
```bash
# List connected devices
xcrun devicectl list devices

# Set device ID from the list above
DEVICE_ID="<device-identifier-from-list>"

# Build for device
xcodebuild -project Bitkit.xcodeproj -scheme Bitkit -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath build build

# Install app on device
xcrun devicectl device install app --device $DEVICE_ID build/Build/Products/Debug-iphoneos/Bitkit.app

# Launch app with console output
xcrun devicectl device process launch --device $DEVICE_ID to.bitkit --console
```

**From Xcode:**
1. Open `Bitkit.xcodeproj`
2. Select your device from the destination dropdown
3. Press Cmd+R to build and run

**Note:** The project includes a "Remove Static Framework Stubs" build phase that removes empty `LDKNodeFFI.framework` and `vss_rust_client_ffiFFI.framework` from the app bundle. These are static UniFFI libraries (linked at compile time), not dynamic frameworks; leaving the stubs breaks install and TestFlight validation.

### After Bumping a Rust/UniFFI Dependency

```bash
# Clear the explicit precompiled module caches, then rebuild
just clean modules
```

Bumping `bitkit-core`, `ldk-node`, `paykit` or `vss-rust-client-ffi` changes the size of the generated FFI header, which invalidates Xcode's `.pcm` cache and fails the build with `file '...FFI.h' has been modified since the module file '....pcm' was built`, cascading into misleading `cannot find 'uniffi_*_checksum_func_*' in scope` errors. See the README Troubleshooting section for how to tell this apart from a genuinely stale SPM binary artifact — the two produce the same `cannot find checksum func` symptom but need very different fixes.

### Code Formatting
```bash
# Install SwiftFormat (CI pins 0.64.6; `.swiftformat` sets it as the minimum version)
brew install swiftformat

# Format all Swift code
swiftformat .

# Check formatting the way the CI `lint` workflow does
swiftformat --lint .

# Setup git hooks for automatic formatting on commits
npm install -g git-format-staged
./scripts/setup-hooks.sh
```

### Localization
```bash
# Validate translations (checks for missing translations and validates translation keys)
node scripts/validate-translations.js
```

**Note:** Translations live in this repository. When adding or changing an English string, add or update its translation in every `*.lproj/Localizable.strings` in the same PR.

**Rail-specific copy:** when a shared message needs wording for one payment rail, add a new key with the rail as suffix (`wallet__send_dialog2_usdt` next to `wallet__send_dialog2`) and leave the shared key unchanged.

### Testing

```bash
# Unit and UI tests — Xcode Test Navigator, Cmd+U, or:
xcodebuildmcp simulator test

# AI device tests (Trezor emulator, developer-triggered) — see Docs/AI_DEVICE_TESTS.md
```

Separately from the test suites, `journeys/` holds XML walkthroughs of app behaviour that an agent
evaluates by driving a running simulator — number pad caps, widget flows, hardware wallet pairing
and the Transfer Unavailable sheet. Nothing in `.github/workflows` runs them; reviewers drive the
ones a PR lists. Read `journeys/README.md` before running or writing one, and see the Journeys
section under Code Style & Conventions.

## Architecture

### SwiftUI Patterns (CRITICAL)

This project follows **modern SwiftUI patterns** and explicitly **AVOIDS traditional MVVM with ViewModels**. The architecture uses:

1. **@Observable Objects for Business Logic**
   - Use `@Observable class` for shared business logic instead of ViewModels
   - Inject via `.environment(businessLogic)`
   - Retrieve with `@Environment(BusinessLogic.self)`
   - Example: `@Observable class UserManager { var users: [User] = []; func loadUsers() async { } }`

2. **Native SwiftUI Data Flow**
   - `@State` for local view state only
   - `@Binding` for two-way data flow between parent/child views
   - `@Observable` for shared business logic objects
   - All state mutations must happen on `@MainActor`

3. **Lifecycle Management**
   - Use `.task` modifier for async operations (NOT `.onAppear`)
   - `.task` automatically cancels when view disappears
   - Async operations should delegate to `@Observable` business logic objects

4. **Component Design**
   - **Always reuse existing components** before creating new ones — check `Components/` for buttons, text styles, layouts, and other shared UI. If identical or near-identical UI exists elsewhere in the codebase, extract it into a shared component rather than duplicating it.
   - Use the project's text components (`DisplayText`, `HeadlineText`, `TitleText`, `SubtitleText`, `BodyMText`, `BodyMSBText`, `BodySSBText`, `BodySText`, `CaptionMText`, `CaptionText`) instead of raw `Text().font().foregroundColor()` chains.
   - Decompose views into small, focused, single-purpose components
   - Use descriptive names (e.g., `UserProfileCard` not `Card`)
   - Prefer composition over deep view hierarchies
   - Components should be independent and reusable with generic data types

### Core Architecture Layers

```
┌─────────────────────────────────────────────────┐
│              Views (SwiftUI)                    │
│  - MainNavView, Activity, Wallet, Settings     │
│  - Small, focused components                    │
└─────────────────┬───────────────────────────────┘
                  │
┌─────────────────▼───────────────────────────────┐
│        @Observable Business Logic               │
│  - AppViewModel, WalletViewModel, etc.          │
│  - Injected via .environment()                  │
└─────────────────┬───────────────────────────────┘
                  │
┌─────────────────▼───────────────────────────────┐
│              Services                           │
│  - CoreService (BitkitCore bridge)              │
│  - LightningService (LDK Node)                  │
│  - SparkManager (Breez Spark SDK)               │
│  - TransferService, CurrencyService             │
└─────────────────┬───────────────────────────────┘
                  │
┌─────────────────▼───────────────────────────────┐
│         External Dependencies                   │
│  - BitkitCore (Rust): Bitcoin operations        │
│  - LDKNode: Lightning Network operations        │
│  - BreezSdkSpark: the Spark Spending balance    │
│  - Electrum/Esplora: Blockchain data            │
└─────────────────────────────────────────────────┘
```

### Key Components

**App Entry Point:**
- `BitkitApp.swift`: Main app entry, handles AppDelegate setup, push notifications, quick actions
- `AppScene.swift`: Root scene coordinator, manages app-wide ViewModels and lifecycle
- `ContentView.swift`: Root content view

**Services Layer:**
- `CoreService`: Bridge to BitkitCore (Rust), handles Bitcoin operations and activity storage
- `LightningService`: Manages LDK Node lifecycle, Lightning operations, channel management; routes Lightning payments and invoices the channels cannot handle to Spark (`ChannelFreeLightningRail`)
- `TransferService`: Orchestrates Bitcoin/Lightning transfers (send/receive)
- `TransferStorage`: Persists pending transfer state
- `CurrencyService`: Currency conversion and exchange rates
- `ElectrumConfigService`, `RgsConfigService`: Backend configuration
- `ServiceQueue`: Queue system for background operations (`.core`, `.ldk` queues)

**Managers:**
- `SessionManager`: User session state
- `SparkManager`: the Spark wallet (Breez SDK): lifecycle, balances, invoices, sends, deposits, withdrawals and the `SPARK_EXIT` exit data (`Docs/Spark.md`)
- `SparkExitManager`: runs the Spark emergency exit, with `SparkExitDriver` as its state machine and `SparkExitStore` for its record (`Docs/SparkExit.md`)
- `PushNotificationManager`: Notification permission and the APNs device token
- `WakeManager`: Registers with the wake gateway, keeps presence while the app is open, and handles background wakes.
  The notification extension decrypts and acknowledges alert wakes through the shared `Services/Wake/` files.
  Wakes stay off unless `Env.wakeGatewayUrl` names a gateway (debug builds: `WAKE_GATEWAY_URL`)
- `ScannerManager`: QR code scanning for payments
- `ToastWindowManager`: App-wide toast notifications
- `TransferTrackingManager`: Tracks pending transfers (new feature)
- `TimedSheets/`: Timed sheet management (backup reminders, high balance warnings)
- `SuggestionsManager`, `TagManager`, `LanguageManager`, `NetworkMonitor`

**ViewModels (Legacy):**
While the project is transitioning away from traditional ViewModels, these still exist but should follow `@Observable` patterns:
- `AppViewModel`: App-wide state (toasts, errors)
- `WalletViewModel`: Wallet state, balance, node lifecycle
- `ActivityListViewModel`: Transaction/payment history
- `TransferViewModel`: Transfer flows (send/receive), Spark funding and Transfer to Savings
- `SparkTransferFlow`: Transfer to Spending quote, deposit and claim
- `NavigationViewModel`, `SheetViewModel`: UI navigation state

**Key Directories:**
- `Components/`: Reusable UI components (buttons, sliders, widgets)
- `Views/`: Feature-specific views (Onboarding, Backup, Security, Wallets, Settings, Transfer)
- `Extensions/`: Swift extensions for utilities and mock data
- `Utilities/`: Helper utilities (Logger, Keychain, Crypto, Haptics, StateLocker)
- `Models/`: Data models (Toast, ElectrumServer, NodeLifecycleState, etc.)
- `journeys/`: XML behaviour specs evaluated by an agent on a simulator (see `journeys/README.md`)
- `Styles/`: Fonts and sheet styles

### Service Queue Pattern

Operations that interact with `CoreService` or `LightningService` must use `ServiceQueue`:

```swift
// For BitkitCore operations
try await ServiceQueue.background(.core) {
    // Core operations here
}

// For LDK Node operations
try await ServiceQueue.background(.ldk) {
    // Lightning operations here
}
```

### Background Work

Work that uses the network and must not stop when the user closes the app (loading the Paykit Server accounts after node start) runs in a detached `Task` wrapped in `BackgroundTime.during(_:_:)`, which asks iOS for background running time (`beginBackgroundTask`), never in a view's or view model's task that ends with the screen. Work that must run again later while the app stays closed is scheduled with `BGTaskScheduler`, as `SparkExitManager` does.

### State Management Patterns

**Node Lifecycle:**
The Lightning node has distinct lifecycle states tracked via `NodeLifecycleState`:
- `.notStarted` → `.initializing` → `.running` → `.stopped`
- Error states: `.errorStarting(String)`

**Transfer Tracking:**
New feature (`TransferTrackingManager`) tracks pending transfers to handle edge cases where transfers are initiated but not completed.

## Important Development Notes

### Security & Bitcoin/Lightning

- Use proper Bitcoin/Lightning terminology in code and naming
- All Bitcoin/Lightning operations belong in the service layer, never in views
- The app uses `StateLocker` to prevent concurrent Lightning operations (`.lightning` lock)
- Keychain is used for sensitive data (mnemonics, passphrases)

### Network Configuration

- The app currently runs on **regtest only** (see `LightningService.swift:92` guard)
- VSS (Versioned Storage Service) authentication is not yet implemented
- Electrum/Esplora server URLs are configurable via `Env`
- E2E builds use local Electrum backend via `E2E_BUILD` compilation flag (override with `E2E_BACKEND`/`E2E_NETWORK` build settings)

### Error Handling

- Use `do-catch` blocks for async operations
- Provide user feedback via toasts: `app.toast(type: .error, title: "...", description: "...")`
- Handle loading, error, and empty states comprehensively
- Consider using `enum LoadingState<T> { case idle, loading, loaded(T), error(Error) }`

### iOS Version Compatibility

- Minimum deployment target is **iOS 17.0**.
- Xcode previews work with the minimum target (iOS 17); they may not work on iOS 18+ due to Rust dependencies.
- Use availability checks only for iOS 18+ features:
  ```swift
  if #available(iOS 18.0, *) {
      // Use iOS 18+ features
  } else {
      // Fallback
  }
  ```

### Performance

- Avoid expensive operations in view body
- Move heavy computations to `@Observable` objects
- Use proper state granularity to minimize view updates
- Use `@ViewBuilder` for repetitive view code

### Accessibility

Ensure accessibility modifiers and labels are added to custom components.

### Figma Designs

- UI PRs with an existing design must link the relevant Figma frames under `### Design`, starting with the latest `Bitkit - Handoff vNN` page in https://www.figma.com/design/ltqvnKiejWj0JQiqtDf2JJ/.
- UI PRs with no available design, including new features, must use `N/A — no design available.` under `### Design`.
- PRs without user-visible UI changes must use `N/A — no UI changes.` under `### Design`.
- Missing or uncertain Figma frames must be reported honestly.
- Never invent a Figma link or require a new design.
- Reviewers may make at most one advisory request per PR when an existing-design UI PR omits its Figma link.
- `N/A — no UI changes.` needs no review request; `N/A — no design available.` may receive the single advisory clarification.
- Missing Figma links never block approval, CI, PR creation, or review readiness.

## Code Style & Conventions

- **SwiftFormat** configuration in `.swiftformat`. RUN `swiftformat --lint .` before pushing: the `lint` workflow fails a PR with unformatted Swift
- **Warnings are errors**: every target builds with `-warnings-as-errors -Wwarning DeprecatedDeclaration` in the project-level `OTHER_SWIFT_FLAGS`, locally and in CI. FIX a new warning rather than silencing it; deprecations stay warnings so an SDK bump does not break the build. KEEP the flags in `OTHER_SWIFT_FLAGS` rather than `SWIFT_TREAT_WARNINGS_AS_ERRORS`: Xcode appends that setting's flag last, which turns deprecations back into errors
- Max line width: 150 characters
- Swift version: 5.10
- Use descriptive names: `isLoadingUsers` not `loading`
- Follow Apple's SwiftUI best practices
- AVOID code comments on private functions, types, etc — PREFER self-documenting names that make intent obvious without explanation; only add a comment when the rationale is genuinely non-obvious (e.g. a workaround, an edge case, or a "why" the code itself can't convey)

### Journeys

`journeys/` holds XML behaviour specs evaluated by an agent driving a simulator — the iOS port of
[`bitkit-android/journeys`](https://github.com/synonymdev/bitkit-android/tree/main/journeys). Read
`journeys/README.md` before running or writing one.

- **PORT the journeys whenever you port an Android feature.** If the Android change ships or touches
  a journey under `bitkit-android/journeys/`, the iOS PR carries the matching journey. A ported
  feature without its journey is an incomplete port.
- KEEP the file name, `<journey name>` and `<action>` prose identical to the Android original so the
  two platforms stay diffable. Change only what the platform forces: `adb` becomes `xcodebuildmcp`,
  and Android `testTag`s become iOS `accessibilityIdentifier`s.
- MATCH the Android identifier string when adding an `accessibilityIdentifier` for a journey — the
  vocabulary is deliberately shared (`N9`, `NRemove`, `TransferUnavailableContinue`, `HardwareTransferToSpending`).
  Record any name that cannot match in the table in `journeys/README.md`.
- PAIR a container identifier with `.accessibilityElement(children: .contain)` so it is queryable.
- ADAPT rather than transcribe when iOS genuinely behaves differently, and say so in the journey's
  `<description>` and the suite README — never assert Android behaviour iOS does not have.
- SKIP a journey only when the iOS feature does not exist, and record it under "Not ported" in
  `journeys/README.md` with what is missing.
- Journeys are **the QA contract for a PR**. A PR with a user-visible change adds or updates the
  journeys that prove it and any journey whose route it changes, and lists them under `#### Journeys`
  in the PR body. Reviewers drive the listed journeys on a device; nothing in `.github/workflows`
  reads `journeys/`. Write a manual test only for a step that needs a capability the Capabilities
  table in [`journeys/README.md`](journeys/README.md) does not list.
- A journey that disagrees with the app is most likely stale rather than evidence of a bug. Say what
  you found and update the journey; escalate only once you have separately confirmed the app is wrong.

#### Running a journey on both platforms

A journey is a shared spec, so when a behaviour is meant to match Android, run the same file on both
sides rather than reasoning about the difference. iOS uses the XcodeBuildMCP CLI above; Android uses
the `android` CLI against a `bitkit-android` checkout, which the `android-cli` agent skill drives:

```bash
android emulator list                  # AVD names; `start` requires one, it has no default
android emulator start Pixel_9         # or `android run` against a connected device
android layout --pretty                # flat JSON of on-screen elements — the snapshot-ui equivalent
android layout --diff                  # only what changed, to keep context small
android screen capture -o shot.png     # secondary; use when layout hits a WebView or animation
```

`android layout` reports each element's `resource-id`, `text`, `content-desc` and `interactions`
(note the hyphens — the JSON keys are not camelCase), so a journey's testTag assertions map onto it
the way the iOS ones map onto `snapshot-ui` identifiers.

The vocabulary really is shared. Settings on both platforms, captured from a live emulator and
simulator, agrees on `Tab-general`, `Tab-security`, `Tab-advanced`, `NavigationBack`, `HeaderMenu`,
`CurrenciesSettings`, `UnitSettings`, `WidgetsSettings` and `QuickpaySettings` — so a comparison run
is mostly signal, and the rows that disagree stand out.

Driving Android input: taps are `adb shell input tap <x> <y>` using an element's `center`. Do not
type long strings — `adb shell input text` silently drops characters (it lost 54 of a 397-character
invoice in testing), and `adb shell cmd clipboard` does not exist on the emulator image. For an
address or invoice, hand it to the app as a URI instead, which also skips the recipient screen:

```bash
adb shell am start -a android.intent.action.VIEW -d "lightning:<invoice>" to.bitkit.dev
```

A cross-platform payment is the sharpest check the two builds agree: take an invoice from one side
(`xcrun simctl pbpaste <udid>` after tapping Copy on iOS) and pay it from the other.

When the two platforms disagree on a journey, write down which it looks like — an intentional
platform difference, or something worth a closer look — in the journey's `<description>` and the
suite README, on both sides, so the next reader does not rediscover it. A disagreement is a prompt to
investigate, not a bug report on its own.

### Changelog

- NEVER edit `CHANGELOG.md` in normal feature/fix PRs; release automation collects changelog fragments into it
- ALWAYS add exactly ONE changelog fragment for user-facing `feat:` and `fix:` PRs; skip for `chore:`, `ci:`, `refactor:`, `test:`, `docs:` unless the change is user-facing
- PUT normal release fragments in `changelog.d/next/` and hotfix fragments in `changelog.d/hotfix/`
- NAME fragments `<issue-or-pr>.<category>.md`, where category is one of `added`, `changed`, `deprecated`, `removed`, `fixed`, or `security`
- WRITE the fragment as one polished user-facing sentence without a leading bullet and without a PR number
- NEVER add multiple changelog fragments for the same PR — summarize all changes in one concise fragment
- Release commits consume fragments with `scripts/collect-changelog.sh --target next|hotfix`, update `CHANGELOG.md`, and delete consumed fragment files
- NEVER modify released version sections manually

## Common Workflows

### Adding a New Feature

1. Identify if business logic should live in an `@Observable` object or existing ViewModel
2. Create UI components in `Components/` or feature-specific views in `Views/`
3. Wire up via `.environment()` injection in `AppScene.swift`
4. Use `.task` for async initialization
5. Add error handling and user feedback (toasts)

### Working with Lightning

1. All Lightning operations go through `LightningService.shared`
2. Lock the Lightning state with `StateLocker.lock(.lightning)` for critical operations
3. Listen to LDK events via `wallet.addOnEvent(id:)` pattern
4. Sync activity list after Lightning events

### Working with Bitcoin

1. Use `CoreService` for Bitcoin operations
2. Activity tracking handles both on-chain and Lightning payments
3. RBF (Replace-By-Fee) is tracked via `ActivityService.replacementTransactions`

### Localization Changes

1. Update translation keys in code
2. Run `node scripts/validate-translations.js` to check for issues
3. Add or update the translation in every `*.lproj/Localizable.strings` in the same PR
