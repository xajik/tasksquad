#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export APP_DIR=${APP_DIR:-"$HOME/Applications"}
/usr/bin/python3 - <<'PY'
import os, pathlib, plistlib, subprocess, tempfile
parent = pathlib.Path(os.environ['APP_DIR']).expanduser()
parent.mkdir(parents=True, exist_ok=True)
destination = parent / 'TaskSquad.app'
legacy = parent / 'TaskSquad Native.app'
previous = destination if destination.exists() else legacy
if previous.exists():
    with (previous / 'Contents/Info.plist').open('rb') as info:
        if plistlib.load(info).get('CFBundleIdentifier') != 'ai.tasksquad.native':
            raise SystemExit(f'Another app already occupies {previous}. Choose a different APP_DIR.')
executables = {str(path.absolute() / 'Contents/MacOS/TaskSquad') for path in (destination, legacy)}
running = subprocess.check_output(['/bin/ps', '-axo', 'comm='], text=True).splitlines()
if executables.intersection(line.strip() for line in running):
    raise SystemExit('Quit TaskSquad before updating its app bundle.')
link = pathlib.Path(os.environ.get('CLI_LINK', '~/.local/bin/tsq')).expanduser()
relink = previous == legacy and link.is_symlink() and link.resolve() == (legacy / 'Contents/MacOS/tsq').resolve()
with tempfile.TemporaryDirectory(prefix='.tasksquad-install-', dir=parent) as temporary:
    staged = pathlib.Path(temporary) / destination.name
    backup = pathlib.Path(temporary) / 'previous.app'
    subprocess.run(['/usr/bin/ditto', 'dist/TaskSquad.app', str(staged)], check=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(staged)], check=True)
    if previous.exists():
        previous.rename(backup)
    try:
        staged.rename(destination)
        if relink:
            with tempfile.TemporaryDirectory(dir=link.parent) as links:
                replacement = pathlib.Path(links) / 'tsq'
                replacement.symlink_to(destination.absolute() / 'Contents/MacOS/tsq')
                replacement.replace(link)
    except BaseException:
        if destination.exists() and not staged.exists():
            destination.rename(staged)
        if backup.exists():
            backup.rename(previous)
        raise
print(f'Installed {destination}')
print(f'CLI: "{destination}/Contents/MacOS/tsq" --version')
PY
