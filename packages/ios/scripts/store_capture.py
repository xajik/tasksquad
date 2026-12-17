"""Capture the active Device Hub display against the synthetic launch workspace."""
import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
import urllib.request

root = Path(__file__).resolve().parents[1]
media = root.parents[1] / "launch/media/native"
build = root / ".build"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("device", help="UDID of a booted simulator")
parser.add_argument("name", help="name of output directory")
parser.add_argument("--resize", action="store_true", help="check conversation continuity from the portrait Duo cover")
parser.add_argument("--display", default="1", help="active simctl screen ID")
parser.add_argument("--appearance", default="light", choices=["light", "dark"])
args = parser.parse_args()
out = build / "store" / args.name
out.mkdir(parents=True, exist_ok=False)
os.chdir(root)
sys.dont_write_bytecode = True
sys.path.insert(0, str(media))
from sample_workspace import workspace

sample = workspace()
sample["teams"][0]["name"] = "Orbit"
names = {"claude": "Studio", "codex": "Backend", "gemini": "Editor", "pi": "Reviewer"}
for agent in sample["agents"]:
    agent["name"] = names[agent["id"]]
for task in sample["tasks"]:
    if task["id"] == "t-release":
        task["subject"] = "Draft the release notes"
sample["tasks"].sort(key=lambda t: t["id"] != "t-release")
sample["messages"]["t-release"][0]["body"] = "Draft a short update for our customers."
sample["messages"]["t-release"][1]["body"] = """## What’s new

**Book a time together**

See when everyone is free in the weekly calendar. Pick a time to start a booking.

Should I add a screenshot of the new calendar?"""
sample["resources"]["notes"][0].update(title="Team availability", content="""## Find a time that works

Show the team’s availability by day so a project lead can book a meeting without checking every calendar.

### Week view

- Highlight the hours everyone shares.
- Show each person’s local time.
- Open a booking when someone selects a time.

### Open question

How should we show colleagues who haven’t set their work hours?""")
seed = out / "sample.json"
seed.write_text(json.dumps(sample))
url = "http://127.0.0.1:18743/__test/state"
try:
    urllib.request.urlopen(url, timeout=1)
except OSError:
    pass
else:
    sys.exit("Another fixture is running on 18743")
server = subprocess.Popen([sys.executable, "scripts/workspace_fixture.py", "--seed", seed])
session = None
status = ["xcrun", "simctl", "status_bar", args.device]
try:
    for _ in range(50):
        if server.poll() is not None:
            sys.exit("Fixture exited")
        try:
            with urllib.request.urlopen(url, timeout=1) as response:
                if json.load(response)["projects"][0]["name"] == "Orbit":
                    break
        except OSError:
            time.sleep(.2)
    else:
        sys.exit("Sample workspace unavailable")
    subprocess.run(status + ["override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100", "--wifiBars", "3", "--cellularBars", "4"], check=True)
    cmd = ["xcodebuild", "-project", "TaskSquad.xcodeproj", "-scheme", "TaskSquad",
           "-destination", "id=" + args.device, "-derivedDataPath", ".build/DerivedData",
           "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
           "-skipPackagePluginValidation", "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-",
           "CODE_SIGN_STYLE=Manual", "COMPILER_INDEX_STORE_ENABLE=NO",
           "-only-testing:TaskSquadUITests/PortalFlowTests/testStoreWalkthrough", "test"]
    with subprocess.Popen(cmd, env=dict(os.environ, TEST_RUNNER_STORE_APPEARANCE=args.appearance, TEST_RUNNER_STORE_RESIZE=str(int(args.resize))),
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as run, (out/"test.log").open("w") as log:
        for line in run.stdout:
            log.write(line)
            log.flush()
            if "TSQ_END_RESIZE" in line and session:
                session.send_signal(signal.SIGINT)
                session.wait(timeout=10)
            resize = re.search(r"TSQ_RESIZE_(318|424)", line)
            if resize and args.resize:
                command = ["xcrun", "devicectl", "device", "appResize"]
                if resize[1] == "318":
                    session = subprocess.Popen(command + ["start", "-d", args.device, "--preferred-size", "954x1272", "--timeout", "50"], stdout=log, stderr=log)
                else:
                    subprocess.run(command + ["set", "-d", args.device, "--preferred-size", "1272x954"], check=True)
            match = re.search(r"TSQ_CAPTURE_([a-z]+)", line)
            if match:
                subprocess.run(["xcrun", "simctl", "io", args.device, "screenshot",
                                "--display=" + args.display, out/(match[1]+".png")], check=True)
        if run.wait() or not (out/"conversation.png").exists():
            sys.exit("Capture failed. See " + str(out/"test.log"))
finally:
    if session and session.poll() is None:
        session.send_signal(signal.SIGINT)
        session.wait(timeout=10)
    subprocess.run(status + ["clear"])
    server.terminate()
    server.wait(timeout=10)
