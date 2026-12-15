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


def outputs(root, kind):
    debug = root / 'Build/Products' / CONFIGURATIONS[kind]
    targets = [root / name for name in CACHES if local_directory(root / name)]
    if local_directory(debug):
        targets.append(debug)
    return targets


def matching_install(state, root, kind, slot):
    # A failed install can leave a different app or recovery backup in this slot.
    name = f'SnipSnapCloudDev{slot}.app' if kind == 'cloud-macos-slot' else 'Snip Snap iOS.app'
    installed = state / 'apps' / f'cloud-slot-{slot}' / name
    built = root / 'Build/Products' / CONFIGURATIONS[kind] / name
    if local_directory(installed) and local_directory(built):
        result = subprocess.run(['/usr/bin/diff', '-qr', '--no-dereference', built, installed],
                                stdout=subprocess.DEVNULL, timeout=10)
        if result.returncode != 1:
            result.check_returncode()
            return installed
    return None


def slot_directories(directory, max_slot):
    if not local_directory(directory):
        return
    for root in directory.iterdir():
        match = re.fullmatch(r'([a-z-]+)-([1-9][0-9]*)', root.name)
        if not match:
            continue
        kind, slot = match.groups()
        if kind in CONFIGURATIONS and int(slot) <= max_slot:
            yield root, kind, slot


def exited(marker, probe):
    if marker.is_symlink() or not marker.is_file():
        return False
    pid = int(marker.read_text())
    if pid <= 1:
        return False
    try:
        probe(pid, 0)
    except ProcessLookupError:
        return True
    return False


def release_abandoned_lock(lock):
    # The simulator's owned-command group can still be writing after its runner exits.
    owner = lock / 'owner'
    group = lock / 'active-command'
    if not local_directory(lock) or not exited(owner, os.kill):
        return
    if os.path.lexists(group):
        if not exited(group, os.killpg):
            return
        group.unlink()
    owner.unlink()
    lock.rmdir()


def candidates(state, max_slot):
    for lock, _, slot in slot_directories(state / 'locks', max_slot):
        if os.path.lexists(state / 'claims' / f'slot-{slot}'):
            continue
        try:
            release_abandoned_lock(lock)
        except (OSError, ValueError, OverflowError, RuntimeError) as error:
            print(f'Could not recover {lock.name}. {error}', file=sys.stderr)
        if os.path.lexists(lock):
            print(slot)
    for root, kind, slot in slot_directories(state / 'build', max_slot):
        try:
            if orphaned(state, root, slot):
                targets = outputs(root, kind)
                if targets:
                    yield root, kind, slot, targets
        except (OSError, ValueError, RuntimeError) as error:
            print(f'Skipping {root.name}. {error}', file=sys.stderr)
            print(slot)


def prune(state, max_slot):
    if state.is_symlink():
        return
    state = state.resolve(strict=True)
    pending = list(candidates(state, max_slot))
    if not pending:
        return
    # Without a UTF-8 locale lsof escapes non-ASCII bytes in file names.
    try:
        open_files = subprocess.check_output(
            ['/usr/sbin/lsof', '-nP', '-F0n', '-u', str(os.getuid())], timeout=10,
            env=dict(os.environ, LC_ALL='en_US.UTF-8'))
    except (OSError, subprocess.SubprocessError):
        for _, _, slot, _ in pending:
            print(slot)
        raise

    trash = os.environ.get('SNIP_SNAP_TRASH', '/usr/bin/trash')
    for root, kind, slot, targets in pending:
        if any(b'\0n' + os.fsencode(path) + end in open_files
               for path in (root, state / 'apps' / f'cloud-slot-{slot}') for end in (b'/', b'\0')):
            # Reusing this number would let the next launch stop the running app.
            print(slot)
            continue
        try:
            installed = matching_install(state, root, kind, slot) if kind.startswith('cloud-') else None
            if installed:
                targets.insert(0, installed)
            if not orphaned(state, root, slot) or not all(local_directory(path) for path in targets):
                continue
            # Stop on error so a failed install removal keeps its matching build for retry.
            subprocess.run([trash, '-s', *targets], stdout=subprocess.DEVNULL, check=True, timeout=30)
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            print(f'Could not trash {root.name}. Will retry on the next pass. {error}', file=sys.stderr)
            continue
        print(f'Moved unused Snip Snap Dev build to Trash ({root.name}).', file=sys.stderr)


if __name__ == '__main__':
    try:
        prune(Path(sys.argv[1]), int(sys.argv[2]))
    except (OSError, subprocess.SubprocessError) as error:
        sys.exit(f'Dev build cleanup stopped: {error}')
