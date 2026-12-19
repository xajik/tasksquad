# TaskSquad for iOS • App Store handoff

[Browse the gallery](index.html) · [Submission worksheet](review/submission.md) · [Test evidence](review/verification.md)

The English (U.S.) iPhone draft leads with the [illustrated gallery](review/team-inbox-preview.png). Upload the four [1206 × 2622 PNGs](screenshots/en-US/team-inbox) in numerical order. Each pairs original artwork with a cropped light appearance capture. The metadata files contain proposed copy.

## Product page

- [Description](metadata/en-US/description.txt), [subtitle](metadata/en-US/subtitle.txt), [promotional text](metadata/en-US/promotional_text.txt) and [keywords](metadata/en-US/keywords.txt) are separate plain-text fields.
- [Review notes](review/review-notes.txt) assume an isolated review account and host. Verify both before using the notes. [TestFlight copy](review/testflight.txt) includes the tester walkthrough.
- The [app icon](branding/TaskSquad-1024.png) is the original opaque 1024 × 1024 asset. The binary supplies the App Store icon.
- Use the numbered screenshots in each display folder in order. On compact displays the inbox leads into the conversation. The larger layouts show those views together. The remaining images show a shared note and agent status. No preview video is included.

## Full-screen source captures

| Device | Size | Appearance | Count |
| --- | --- | --- | --- |
| [iPhone 17](screenshots/en-US/iphone-17) | 1206 × 2622 | Dark | 4 |
| [iPhone 18 Pro Max](screenshots/en-US/iphone-18-pro-max) | 1320 × 2868 | Light | 4 |
| [Duo outer](screenshots/en-US/iphone-duo-outer) | 1398 × 2034 | Dark | 4 |
| [Duo inner](screenshots/en-US/iphone-duo-inner) | 2853 × 2007 | Light | 3 |
| [iPad Pro 13-inch](screenshots/en-US/ipad-pro-13) | 2064 × 2752 | Light | 3 |

Screenshots show the running native app with synthetic project data. Each JPEG retains the original display dimensions. See the [checked inventory](review/screenshots.csv) for upload order and checksums. Use the correct App Store Connect display slot for each group. These folders are for manual selection, separate from any automatic Fastlane upload.

The captures follow Apple's [asset best practices](https://developer.apple.com/app-store/asset-best-practices/) and [screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/). The full-screen captures contain no additional banners, pricing, device mockups or invented UI.

## Additional compact iPad check

The iPad mini (A20 Pro) kept the task reply accessible while rotating from portrait to landscape and back. On this simulator, the foreground window changed from 756 to 1158 points wide and returned to 756. The selected conversation remained open. This checks a regular iPad changing layout across widths; the iPad Pro gallery shows its portrait window.

## macOS product page and TestFlight

The Mac gallery and TestFlight handoff are prepared separately from iOS. See [Mac screenshots](screenshots/macOS/en-US/README.md), [Mac TestFlight checklist](review/macos-testflight.md), and [Mac English metadata](metadata/mac/en-US/). The gallery contains five 2880 × 1800 dark appearance PNGs in upload order. Confirm the Mac display slot in App Store Connect before upload. The checklist leaves the archive build number to be confirmed from the signed build.
