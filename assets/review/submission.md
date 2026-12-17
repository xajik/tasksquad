# TaskSquad • App Review preparation

[App Store Connect](https://appstoreconnect.apple.com/apps/6848587569/distribution) · [TestFlight](https://appstoreconnect.apple.com/teams/ae4c51b9-845c-4e99-b301-e51a99f11c1c/apps/6848587569/testflight)

## Release decision

The iOS listing for `ai.tasksquad.portal` has a 1.0 draft with automatic release after approval. The valid TestFlight build is 0.1.18 (19). No build was selected in the draft when checked. Keep 1.0 for launch and prepare a matching 1.0 (20) archive after resolving review issues. Alternatively, align the editable store version with the existing binary if shipping it unchanged. Verify the selected build in App Store Connect. Use manual release if a coordinated launch is important.

## Listing worksheet

| Field | Prepared value or decision |
| --- | --- |
| Locale | English (U.S.) |
| Name and subtitle | TaskSquad • An inbox for your AI agents |
| Primary / secondary | Developer Tools / Productivity |
| Pricing | Propose free download for existing account holders. Confirm plan entitlements, storefronts, pricing and paid feature eligibility before submission. |
| Rights | Proposed 2026 TaskSquad, matching the site footer. Verify the legal rights holder and permission for displayed third-party content. |
| URLs | [Support](https://tasksquad.ai/howto), [marketing](https://tasksquad.ai/), [privacy](https://tasksquad.ai/policy), [terms](https://tasksquad.ai/terms). All returned HTTP 200 on 17 December 2026. The getting-started page includes contact@tasksquad.ai. Check mobile-specific help and contact visibility on the release build. |
| License | Apple's standard license unless the owner specifies a custom agreement. |
| Release notes | Initial listing. No previous public version to describe. |
| Review contact | Supply an authorized first and last name, monitored email and phone with country code. The public help address is contact@tasksquad.ai. Confirm it reaches the review contact. |
| Review access | Sign-in required. Provide a separate reviewer account and a reliable Google or GitHub sign-in path without personal MFA, invitations or one-time intervention. Enter credentials only in Apple's private form. |
| Storefront declarations | Check agreements, EU trader status, regional AI service disclosures, and availability before enabling the corresponding territories. Do not guess the legal status. |

## Required owner and engineering checks

1. **Review environment.** Provision an isolated workspace with sample tasks, notes, a disposable repository and an online agent. Limit the host's permissions and remove personal files, credentials and production access. Test the exact login, task and Portal steps from a clean install. Keep it online throughout review. The simulated Orbit data used for screenshots is absent from the signed release. Use [review notes](review-notes.txt) only after verifying those steps. [Apple review guidance](https://developer.apple.com/app-store/review/guidelines/#app-completeness)
2. **Export compliance.** Apple reports a missing declaration for build 19. The iOS client uses system HTTPS/WebSockets, Keychain and CryptoKit SHA-256 for PKCE and local keys. Review the shipping dependencies and service usage before declaring whether only exempt encryption is present. Answer for the iOS binary separately from the desktop daemon. Do not set an exemption flag until confirmed. [Apple export compliance](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/)
3. **Authentication.** The mobile authorization page offers Google and GitHub. Verify that an exception applies or implement a login option satisfying guideline 4.8. Check whether a first sign-in creates an account. If it does, provide in-app account deletion. The reviewed account UI offers sign-out and the policy describes email requests. Check that a privacy link is readily accessible in the app. [Review guidelines](https://developer.apple.com/app-store/review/guidelines/)
4. **Privacy.** Reconcile the worksheet below with the deployed API, analytics, sign-in providers and retention policy. Explain storage of image attachments, live and saved terminal output, and which agent providers receive prompts. Verify consent for any personal data passed to third-party AI services. Review required-reason APIs, including UserDefaults, and the archive's privacy report. [Apple privacy details](https://developer.apple.com/app-store/app-privacy-details/)
5. **Age rating and safety.** Complete the age questionnaire. Review messaging, user-generated content, AI assistant capabilities, unrestricted web access and content controls against actual behavior. Assess reporting, blocking, moderation and contact mechanisms for shared content. Do not assign a numeric rating in advance.
6. **Business model and access.** Confirm how Pro-only Portals and other paid functionality are entitled under guideline 3.1. Explain that commands run on a connected computer, with no local iOS provider execution. Verify access controls and document the review host's restrictions. Verify real-device behavior before release.
7. **Accessibility.** Verify VoiceOver reading order, contrast, larger text, Reduce Transparency, Reduce Motion and keyboard navigation across the full workflow before declaring supported accessibility features. Screen captures and a passing large-text scenario alone do not establish those claims.

## Privacy worksheet for confirmation

| Data to audit | Likely category and purpose |
| --- | --- |
| Account email, display name, user and team identifiers | Contact information and user ID, linked to account for authentication and app functionality |
| Task conversations, notes, comments, prompts, commands and logs | Messages and other user content, linked to project for app functionality. Check what is retained beyond a live session. |
| Attached screenshots and images | Photos or videos, linked for app functionality. Confirm retention, deletion and provider access. |
| Agent and session identifiers, heartbeat data | Assess identifiers and diagnostics. Confirm whether any identify a device or individual. |
| Browser sign-in events, usage analytics and failures | Verify collection by each SDK or service, purpose and linkage. Distinguish the project statistics view from telemetry. |
| Advertising or cross-app tracking | No tracking declaration prepared. Confirm across providers and web sign-in before answering. |

No credentials, questionnaire answers, tester invitations, listing edits or submission actions are included in these files.
