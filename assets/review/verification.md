# Device Hub and App Store verification

17 December 2026 • Xcode 27.2 • iOS and iPadOS 27.2 simulators • TaskSquad debug client

The UI tests drove the SwiftUI app against an isolated local HTTP fixture. Each screenshot walkthrough selected a task, checked the Reply button was hittable and inside its window, opened a shared note and visited Agents. The sample project contains invented work and no customer records. The table covers the passing runs after correcting the UI and test navigation.

| Target | Checks | Result |
| --- | --- | --- |
| iPhone 17 | Create a note and add a comment, dark mode at accessibility size 3, failed reply with image and exactly one successful retry, rotate with task open, dark screenshot walkthrough | Passed |
| iPhone 18 Pro Max | Light screenshot walkthrough, compact navigation | Passed |
| iPhone Duo outer | Dark screenshot walkthrough, vertical controls, Back, reply bounds; resized cover window at 318- and 424-point requested widths with reply still hittable | Passed |
| iPhone Duo inner | Large text and dark mode, filter and reset, rotation, light screenshot walkthrough, sidebar scrolling | Passed |
| iPad Pro 13-inch (M5) | Portrait split view, first tap on a note after changing sections, light screenshot walkthrough | Passed |

## What changed

- In iPad portrait, a sidebar overlay intercepted the first tap on a note. The app now dismisses that overlay after selecting a section. The tested 1032-point window showed the note on the first tap. The sidebar starts expanded from 1100 points.
- Dark glass controls now use the lighter brand blue. Solid prominent buttons retain the deeper blue. The writing area and record content retain opaque backing. The system provides navigation and glass effects. [Apple materials guidance](https://developer.apple.com/design/human-interface-guidelines/materials)
- The cover display exposes Back outside the navigation bar. The UI tests locate it by identifier and scroll when the unfolded sidebar has more destinations than fit. Initial capture failures were rerun after these corrections.
- The uploaded archive lacked a privacy manifest. The new source declares the app-only UserDefaults reason CA92.1 for preferences and drafts. The simulator target includes the plist. Check the next signed archive and audit dependencies before making store declarations. [Apple required reasons](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons)

## Remaining checks

The two Duo displays were exercised on separate simulators. Device Hub's outer window was resized while the conversation remained open; this checks width adaptation, not a physical fold or state handoff between displays. An iPad mini changed from 756 points wide in portrait to 1,158 points wide in landscape and back. The conversation and reply control stayed present and inside the visible window. A physical hinge transition, keyboard position during folding, VoiceOver, reduced transparency and a production account with a live computer were not verified. These runs do not cover all XCUITests or qualify the existing TestFlight binary for release. [Apple Duo guidance](https://developer.apple.com/design/human-interface-guidelines/designing-for-iphone-duo)

## Reproduce

From the repository's packages/ios folder, run XcodeGen with the project.yml spec, then install scripts/requirements.txt in .build/fixture-env. Use a booted simulator and an unused output name. Check the active display ID with devicectl before capturing. The capture runner owns port 18743 and clears its temporary status bar overrides on exit.

```sh
xcrun devicectl device info displays --device "$UDID"
.build/fixture-env/bin/python scripts/store_capture.py "$UDID" review-light --display 1
.build/fixture-env/bin/python scripts/store_capture.py "$UDID" review-dark --display 1 --appearance dark
```

Raw screenshots and test logs are in .build/store under each run name. Use the active inner display ID for Duo, which was 3 on the test simulator. Export to opaque JPEG at full resolution, verify the dimensions against Apple's specifications, and inspect each screen before uploading. Device Hub exposes only its portrait cover simulator as a capture target, so a separately rotated outer-display capture is not included.
