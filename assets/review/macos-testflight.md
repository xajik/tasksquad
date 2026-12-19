# TaskSquad for macOS • TestFlight preparation

## Beta description

Manage work across AI agents from your Mac. See what needs your attention, reply in the same conversation, check which agents are online and keep project decisions in shared notes. Your team connects its own computers and configures supported command-line tools.

## What to test

1. Sign in with the supplied beta account and open a project with a connected agent.
2. Open a task waiting for input. Read the conversation, reply, and confirm the reply appears once.
3. Start a task and attach a screenshot. Confirm the agent receives the task and the team sees its status change.
4. Open a shared note, add a comment, and follow a linked task.
5. Check the inbox in light and dark appearance. Resize the window and try larger text.
6. If enabled for your account, open a Portal and verify the connected terminal is responsive.

Use sample data. Please report the Mac model, macOS version, TaskSquad build, steps to reproduce and screenshots with private information removed. Send feedback to contact@tasksquad.ai.

## Internal release checklist

- Confirm the macOS app record, bundle identifier, version train, minimum macOS version and distribution certificate in App Store Connect.
- Archive the signed, notarized universal macOS app. Verify the archived bundle version and build number. No TestFlight build number is recorded in this repository, so choose and record it from the archive.
- Upload the archive, wait for processing, select the build for the macOS TestFlight group, and verify export compliance and beta review details.
- Supply a dedicated review account and a reachable sample workspace. Confirm any connected host stays available for the complete beta review.
- Add the five dark appearance Mac screenshots in `../screenshots/macOS/en-US/` to the matching macOS App Store version. These are product-page screenshots, separate from the TestFlight beta description.
- Invite internal testers first. Check the install, sign-in, agent connection, task reply and crash reports before external distribution.
