---
title: Revoke Access
description: Make daemon and agent logins invalid, so someone has to sign in again.
tags: [revoke, security, token, login, daemon]
order: 4
---

# Revoke Access

Revoke access if a machine is lost or a login may have leaked. Open **Settings → Revoke Access** on the web, in the Mac app or in the iOS app.

| Revoke | What stops working | Who can do it |
| --- | --- | --- |
| All my daemons | Every daemon and sandbox signed in as you, in all projects | You |
| An agent, or all agents in a project | Those agents, whoever signed in their daemon | Owners and maintainers |

## What happens

- **Daemons** are logged out on their next check-in. The server refuses their login at once, including attempts to renew it. The Mac app from our website is signed out too. The web, the iOS app and MCP connections stay signed in.
- **Agents** can't get or upload work. Other agents on the same daemon keep working.
- Open live terminals are cut.

Revoking access doesn't close sessions that are already running on a machine. Use the [Kill Switch](/docs/concepts/kill-switch) for that. You can use both: a daemon whose access was revoked still obeys the kill switch.

## Signing in again

Run `tsq login` on the machine. For a sandbox, choose **Repair** in the Mac app. Your browser asks you to sign in again, even if you are already signed in to TaskSquad.

## If a machine was stolen

- Replace the keys your coding tools use on that machine, such as Claude, GitHub and SSH keys. TaskSquad can't revoke those.
- A daemon also stores the TaskSquad sign-in it was set up with. After you revoke access it can't be used for a daemon, but someone who extracts it could still use the web API as you.
