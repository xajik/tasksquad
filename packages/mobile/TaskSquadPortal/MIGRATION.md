# Shared iOS/macOS portal migration

Living tracker for unifying the iOS app (`packages/ios`) and the macOS native portal
(`packages/macos/Sources/TaskSquad/Customer*`) on this package. **Update the checklist
in the same commit as the work**, so any commit on `main` is a valid resume point.

## Goal

Both apps use one implementation for workspace behavior and reusable UI, and keep
native shells: navigation, windows, auth, pickers, keyboard handling, daemon screens.
`DESIGN.md` is authoritative. The web portal (`packages/portal`) stays the
behavioral reference through existing Worker contracts. No Worker or DB changes.

| Product | Owns |
|---|---|
| `TaskSquadPortal` | `CustomerAPI`, `WorkspaceStore`, `RecordDetailStore`, `WorkspacePolicy`, `WorkspaceEditor`, drafts, `MarkdownBlock`, terminal transport |
| `TaskSquadDesign` | `TSQTheme` tokens, `TSQButtonStyle`/`TSQLabelStyle`, Lucide/brand SVGs (`Vectors/`), generated `Assets.xcassets` |
| `TaskSquadPortalUI` | Shared SwiftUI content: `TSQBadge`, `MarkdownContent`, … |

## Resume protocol

1. `git log --oneline -- packages/mobile packages/ios packages/macos` and read the checklist below.
2. Run the gates and confirm they are green before you change anything:
   ```bash
   (cd packages/mobile/TaskSquadPortal && swift test)
   (cd packages/macos && make test && make test-compatibility && ARCHS=arm64 make app-check)
   (cd packages/ios && make build && make e2e-contract)   # e2e-contract starts the :18743 fixture; plain `make test` fails without it (~8 min)
   ```
3. Pick the first unchecked item. One item per commit, and tick it in this file in that commit.

## Checklist

### A. Stabilize the in-progress work
- [x] Shared design product: `TSQTheme`, button/label styles, 60 Lucide icons and brand SVGs moved from macOS
- [x] `Theme`/`MobileTheme` reduced to typealiases; macOS UI files import `TaskSquadDesign`
- [x] Packaging ships every SwiftPM bundle (`build-app.sh`, `make preview-customer`); `check-app.sh` verifies the design bundle
- [x] Copied SVG folder renamed `Resources` → `Vectors` (an iOS flat bundle containing `Resources/` fails codesign)
- [x] `TSQResources.bundle` is a non-trapping lookup (optional) instead of `Bundle.module`
- [x] Icon digests live in `IconHashes/` (not shipped); the generator prunes imagesets whose SVG was removed
- [x] Docs and reviewed iOS screenshots restored after accidental deletion

### B. Named operations (shared mutation construction)
- [x] Fix `WorkspaceStore.mutate` scoping: key on account+project only, so section/filter changes don't drop a successful result (prevents duplicate resubmits)
- [x] Replace the global `busy` guard with per-operation dedup (`inFlight: Set<String>`), never failing silently
- [x] `WorkspaceOperation` (named constructors → path/method/body/files), `WorkspaceStore.perform(_:)`, route table tests
- [x] Migrate the macOS call sites (`CustomerWorkspace`, `CustomerTaskDetail`, `CustomerNoteDetail`, `ApplicationWorkspace`)
- [x] Migrate the iOS call sites (`MobileRecordDetail`, `PortalHomeView`); remove the app-level `perform(path:method:)`
- [x] Both apps key drafts by `WorkspaceStore.draftScope` (origin/account/project/operation). macOS gains create-editor and inline-reply drafts, cleared on sign-out. iOS `MobileDraftStore` stays as a thin adapter that picks the fixture `UserDefaults` suite in UI tests. Drafts saved under the old dotted iOS keys are not migrated.
- [x] Tests: `WorkspaceEditor` validation (incl. conveyor schedules, now shared instead of macOS-only), `StatusPresentation`, draft-scope isolation

### C. Store completion
- [x] Single shared poll driver (`WorkspaceStore.poll(refreshWorkspace:onTick:)`). Timer ticks coalesce, explicit refreshes never do. macOS chains detail and notifications from it, and the background notifier fetches only when the inbox isn't visible.
- [x] iOS detail screen uses the shared driver in detail-only mode. It was never a double poll: `NavigationStack` cancels the inbox poller while the detail screen is pushed.
- [x] `CustomerWorkspaceModel`: `path(for:)` and `teamPath` removed. `agentName`, `isOwner`, `isMaintainer`, `isPro` and `currentTeam` delegate to `WorkspaceStore`.
- [x] `RecordDetailStore` fetches note comments and tasks concurrently. `PortalLifecycle` (waiting/starting/connected/failed/ended) drives both terminal screens, the close button and the 3-live limit. macOS ended Portals now read "Portal completed" instead of "Portal done".
- [x] Tests: pagination survives refresh, out-of-order detail, account switch during `connect`, poll cancellation

### D. Shared content components
- [x] `TSQCard`, `TSQEmptyState`, `TSQErrorBanner`, `TSQStatusDot` and `TSQPageHeader` live in `TaskSquadPortalUI`. `TSQIcon` (asset catalog) is in `TaskSquadDesign`. macOS uses them via aliases. iOS uses the empty state, error banner and icon (`MobileIcon` wraps `TSQIcon`).
- [x] `TSQRecordRow`, plus `RecordAction` and `WorkspaceSection` presentation in `TaskSquadPortal` (shared titles, icons, grouping, filters, record actions)
- [ ] `ConversationMessage` + authenticated attachments, `PhaseSummary`, `MetricTile`, `TerminalConnectionHeader`
- [x] `MarkdownContent` uses `TSQTheme` tokens (and table header tint spans the row); `MarkdownBlock.parse` tests moved to `MarkdownBlockTests`
- [x] `TaskSquadPortalUI` render smoke tests (`Tests/TaskSquadPortalUITests`, macOS `ImageRenderer`): icons must draw non-blank pixels, and components render in light and dark

### iOS navigation shell
- [x] Phone slide-over / iPad split sidebar; library grouping; dedicated Projects and Account screens; `list-filter` view-options menu (Inbox status/origin, archived notes, memory category, library)
- [x] Explicit visible-route polling ownership; shared store, project preferences, permissions and drafts retained
- [x] Contract navigation helpers and coverage for utility Back, project search/retry, no projects and member settings
- [x] Mobile quick actions: one FAB per screen for the primary action, `…` menu for secondary record actions, Back-only pushed screens (DESIGN.md §9.11)
- [ ] Review new phone/iPad light/dark navigation evidence (`packages/ios/screenshots/sidebar-navigation/`)

### Action graphs
- [x] Shared logic in `TaskSquadPortal/Graph`: models, default policy, named operations, `GraphStore`, the canvas model and ports of the web's graph libs. `GraphModelTests` fails if the default policy drifts from `worker/src/graph/default-policy.json`. `GraphLayoutTests` compares positions with a golden file; after changing `portal/src/lib/graphLayout.ts`, regenerate it with `bun packages/mobile/TaskSquadPortal/scripts/graph-layout-golden.ts` from the repo root.
- [x] macOS UI (`CustomerGraph*.swift`): list, create, clone, settings, close, run/pause, canvas and inspector, all eight tabs, and the graph panel and reply rules in inbox tasks
- [ ] iOS UI. Until then `WorkspaceSection.mobileUnsupported` hides the Graph section on iOS.

### Structured replies and approval forms
- [x] `StructuredBody.swift` ports the web's `lib/formatBody.ts` and `lib/approval.ts` on Yams: JSON/YAML agent replies show as a headline and rows (`StructuredBodyView`), with Show Raw. A `needs_input` request in the newest agent message replaces the reply field with `ApprovalFormView`, which sends a YAML `approval_response`. Wired into macOS `CustomerTaskDetail` and iOS `MobileRecordDetail`. `portal/src/lib/approval.test.ts` parses the Swift golden `Tests/TaskSquadPortalTests/Fixtures/approval-response-golden.yaml`, so change both together.

### E. Remove compatibility layers
- [x] `PortalAPI` deleted. `CustomerAPI` (in `CustomerSession.swift`) provides `terminalSession`, the PKCE exchange and token revocation, and both terminals use it. `PortalTerminalSession`'s auth-stop now recognizes `CustomerAPIError`; macOS tickets never matched the old `PortalAPIError` check.
- [ ] Drop the `Theme`/`MobileTheme` typealiases (optional, mechanical; `MobilePrimaryButtonStyle` is gone)

### F. CI and evidence
- [x] `macos-native.yml` triggers on `packages/mobile/**`; runs `swift test` for this package
- [x] iOS CI (`.github/workflows/ios-native.yml`): `scripts/resolve_simulator.py` picks the newest iPhone runtime, records it in the job summary, and fails if there is none. Then `make build` and `make e2e-contract`. **Not yet observed green on GitHub:** check the first run, since the runner's Xcode must support the project's SDK.
- [ ] Regenerate reviewed light/dark screenshots on both platforms from the fixture

## Notes and decisions
- `TSQIcon` loads SVGs from `Vectors/` on macOS and the asset catalog on iOS. The GitHub macOS runner's SwiftPM *copies* `Assets.xcassets` uncompiled (no `Assets.car`), so catalog images are blank in CI-built macOS apps. `RenderSmokeTests` guards this.
- If `test08TerminalControlInputAndResize` fails on rotation (`landscape` waiter times out and the screenshot stays portrait), the simulator is stuck in portrait. Run `xcrun simctl shutdown all` and rerun. It is not a code regression.
- Task removal: both apps offer **Close**, **Cancel** (`PUT /tasks/:id {status: cancelled}`) and **Delete** (`DELETE /tasks/:id`) from the shared `RecordAction` list.
- `createPayload` drops `scheduled_at: null` and empty `close_steps`, as macOS did before, for both apps.
- Icon sources: `scripts/vendor-icons.mjs` (macOS) writes `Sources/TaskSquadDesign/Vectors/Icons`. `packages/ios/scripts/generate_icons.swift` (run by `make build` in `packages/ios`) regenerates PDF imagesets when a source digest changes.
- The macOS tray icon (`Brand/tray.svg`) stays in the app bundle (`TaskSquad_TaskSquad.bundle`), since it is platform-specific.
