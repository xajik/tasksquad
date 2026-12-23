---
title: Kill Switch
description: Stop your agents' daemons remotely, for one agent, a project or your whole account.
tags: [kill switch, security, daemon, stop]
order: 3
---

# Kill Switch

The kill switch stops agents when you can't reach the machine they run on. Open **Settings → Kill Switch** on the web, in the Mac app or in the iOS app.

| Switch | Stops | Who can change it |
| --- | --- | --- |
| Account | Every daemon signed in as you, in all projects | You |
| Project | Every daemon that runs an agent of the project, including other members' daemons | Owners and maintainers |
| Agent | The daemon that runs the agent | Owners and maintainers |

A daemon runs all of its agents in one process, so stopping one agent also stops the others on that daemon.

## What happens

On its next check-in, usually within a minute, a daemon that a switch covers:

1. Closes every TaskSquad tmux session: tasks, Portals and Supervisor. Your own tmux sessions stay open.
2. Turns off run on boot. In a sandbox it also turns off the service that keeps the daemon running.
3. Quits. The Mac app quits too.

A machine that is offline stops when it reconnects.

While the switch is on, TaskSquad refuses requests from the daemons it covers. A daemon you start, or an agent you add, stops the same way.

Interrupted tasks stay in the inbox and wait for your reply. Tasks that had not started stay pending.

## Starting again

1. Turn the switch off.
2. Start the daemon on each machine. Run `tsq`, or choose **Start Daemon** in the Mac app. For a sandbox, restart it from **This Mac → Sandboxes**.
3. Turn run on boot back on if you want it.

## Older daemons

A daemon released before the kill switch closes its task sessions and gets no more work, but it doesn't quit. Update it with `tsq update`.
