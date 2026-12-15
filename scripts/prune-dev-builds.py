"""Move orphaned Dev output to Trash while dev-slot.sh holds the allocation lock."""
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from xml.parsers.expat import ExpatError


CONFIGURATIONS = {
    'slot': 'Debug',
    'ios-slot': 'Debug-iphonesimulator',
    'ios-device-slot': 'Debug-iphoneos',
    'cloud-macos-slot': 'Debug',
    'cloud-ios-slot': 'Debug-iphoneos',
}
CACHES = (
    'Build/Intermediates.noindex', 'CompilationCache.noindex', 'Index.noindex',
    'ModuleCache.noindex', 'SDKExplicitPrecompiledModules', 'SDKStatCaches.noindex',
)


def missing_worktree(root):
    info = root / 'info.plist'
    if not info.is_file() or info.is_symlink():
        return False
    try:
        metadata = plistlib.loads(info.read_bytes())
        workspace = Path(metadata['WorkspacePath'])
    except (ValueError, TypeError, KeyError, plistlib.InvalidFileException, ExpatError):
        return False
    if not workspace.is_absolute() or workspace.name != 'SnipSnap.xcodeproj' or '..' in workspace.parts:
        return False
    try:
        workspace.parent.lstat()
    except FileNotFoundError:
        return True
    return False


def local_directory(path):
    return path.is_dir() and path.resolve() == path


def orphaned(state, root, slot):
    # A released claim alone says nothing about the lifetime of its worktree.
    return (not os.path.lexists(state / 'claims' / f'slot-{slot}') and
            not os.path.lexists(state / 'locks' / root.name) and
            local_directory(root) and missing_worktree(root))


def outputs(state, root, kind, slot):
    debug = root / 'Build/Products' / CONFIGURATIONS[kind]
    targets = [root / name for name in CACHES if local_directory(root / name)]
    if not local_directory(debug):
        return targets
    targets.append(debug)
    if kind.startswith('cloud-'):
        # A failed install can leave a different app or recovery backup in this slot.
        name = f'SnipSnapCloudDev{slot}.app' if kind == 'cloud-macos-slot' else 'Snip Snap iOS.app'
        installed = state / 'apps' / f'cloud-slot-{slot}' / name
        if local_directory(installed) and local_directory(debug / name):
            result = subprocess.run(['/usr/bin/diff', '-qr', '--no-dereference', debug / name, installed],
                                    stdout=subprocess.DEVNULL, timeout=10)
            if result.returncode == 0:
                targets.insert(0, installed)
    return targets


def candidates(state, max_slot):
    build = state / 'build'
    if not local_directory(build):
        return
    for root in build.iterdir():
        match = re.fullmatch(r'([a-z-]+)-([1-9][0-9]*)', root.name)
        if not match:
            continue
        kind, slot = match.groups()
        if kind not in CONFIGURATIONS or int(slot) > max_slot or not orphaned(state, root, slot):
            continue
        targets = outputs(state, root, kind, slot)
        if targets:
            yield root, slot, targets


def prune(state, max_slot):
    if state.is_symlink():
        return
    state = state.resolve(strict=True)
    pending = list(candidates(state, max_slot))
    if not pending:
        return
    # Include mapped executables and files held by a build or test process.
    try:
        open_files = subprocess.check_output(
            ['/usr/sbin/lsof', '-nP', '-F0n', '-u', str(os.getuid())], timeout=10)
    except (OSError, subprocess.SubprocessError):
        for _, slot, _ in pending:
            print(slot)
        raise

    trash = os.environ.get('SNIP_SNAP_TRASH', '/usr/bin/trash')
    for root, slot, targets in pending:
        if any(b'n' + os.fsencode(path) + b'/' in open_files
               for path in (root, state / 'apps' / f'cloud-slot-{slot}')):
            # Reusing this number would let the next launch stop the running app.
            print(slot)
            continue
        if not orphaned(state, root, slot) or not all(local_directory(path) for path in targets):
            continue
        try:
            subprocess.run([trash, *targets], stdout=subprocess.DEVNULL, check=True, timeout=30)
        except (OSError, subprocess.SubprocessError) as error:
            print(f'Could not trash {root.name}. Will retry on the next pass. {error}', file=sys.stderr)
            continue
        print(f'Moved unused Snip Snap Dev build to Trash ({root.name}).', file=sys.stderr)


if __name__ == '__main__':
    try:
        prune(Path(sys.argv[1]), int(sys.argv[2]))
    except (OSError, subprocess.SubprocessError) as error:
        sys.exit(f'Dev build cleanup stopped: {error}')
