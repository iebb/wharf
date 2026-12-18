"""Runner-local checks for one disposable simulator. Only seed writes simulator state."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import time
import uuid


APP = 'ad.neko.wharf'
GROUP = 'group.ad.neko.wharf'
PHASES = ('ready', 'seed', 'baseline', 'old-relaunch', 'installed', 'launch', 'relaunch', 'ui')
DEFAULTS = {'appearance': 'dark', 'home.view': 'grid'}
MARKER = 'Archive/Carryover.txt'

# Build 8 awaits these writers in sequence, but catches individual errors.
# Its very last step is creating the empty Documents Only/Archive directory.
FIXTURES = {
    'Verification files': ('Sample.txt', 'Other.txt', 'Harbour Walk.mp4', 'Morning Tide.m4a',
                           'Evening Tide.m4a', 'Slow Tide.m4a', 'Night Swim.mkv', 'Pier.png'),
    'Editor samples': ('TransferQueue.swift', 'sync.py', 'settings.json', 'README.md', 'Locked notes.txt'),
    'Harbour Photos': (*(f'IMG_{i}.jpg' for i in range(4100, 4114)), 'Edits/IMG_4100 edit.jpg', 'Captions.txt'),
    'Harbour Videos': ('Breakwater.mp4', 'Ferry Crossing.mov', 'Gulls at Dusk.mp4', 'Tide Turning.mp4'),
    'Harbour Music': ('01 Lantern Row.m4a', '02 Slipway.m4a', '03 Last Ferry Home.m4a',
                      '01 Mudflats.m4a', '02 Heron.m4a', '03 Turn of the Tide.m4a', 'untitled take 3.m4a'),
    'Player Lyrics Check': ('Lantern Row.m4a', 'Lantern Row.lrc', 'Untitled Test Tone.m4a'),
    'Mixed Folder': ('Snapshot 1.jpg', 'Snapshot 2.jpg', 'Snapshot 3.jpg', 'Short Clip.mp4',
                     'Voice Memo.m4a', 'Notes.txt', 'Plan.txt'),
    'Documents Only': ('Invoice.txt', 'Letter.txt', 'Readme.txt', 'Todo.txt'),
}


def require(condition):
    if not condition:
        raise ValueError


def directory(path, *parts):
    require(stat.S_ISDIR(path.lstat().st_mode))
    for part in parts:
        path = path / part
        require(stat.S_ISDIR(path.lstat().st_mode))
    return path


def regular(path):
    require(stat.S_ISREG(path.lstat().st_mode))
    return path


def digest(path):
    sha = hashlib.sha256()
    size = 0
    with regular(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            size += len(block)
            sha.update(block)
    return [size, sha.hexdigest()]


def inventory(root):
    # Include hidden entries and empty folders; reject symlinks and special files.
    tree = {}

    def visit(folder):
        for path in folder.iterdir():
            name = path.relative_to(root).as_posix()
            if stat.S_ISDIR(path.lstat().st_mode):
                tree[name] = None
                visit(path)
            else:
                tree[name] = digest(path)

    visit(directory(root))
    return tree


def wait_for_fixtures(root):
    deadline = time.monotonic() + 90
    previous = None
    while time.monotonic() < deadline:
        try:
            directory(root, 'Documents Only', 'Archive')
            tree = inventory(root)
            if (tree == previous and not any(name.endswith('.raw.m4a') for name in tree)
                    and all(tree.get(f'{folder}/{name}') and tree[f'{folder}/{name}'][0] > 0
                            for folder, names in FIXTURES.items() for name in names)):
                return tree
            previous = tree
        except FileNotFoundError:
            previous = None
        time.sleep(1)
    raise TimeoutError


def simctl(*args, **kwargs):
    return subprocess.run(['xcrun', 'simctl', *args], capture_output=True,
                          check=True, timeout=30, **kwargs).stdout.decode().strip()


def container(device, kind):
    path = Path(simctl('get_app_container', device, APP, kind))
    require(path.is_absolute())
    return directory(path)


def binaries(app, old):
    info = plistlib.loads(regular(app / 'Info.plist').read_bytes())
    require(info['CFBundleIdentifier'] == APP and info['WharfAppGroup'] == GROUP)
    version = (info['CFBundleShortVersionString'], info['CFBundleVersion'])
    require(version == (('1.0', '8') if old else ('1.0.2', '1')))
    require(info['CFBundleExecutable'] == 'Wharf')
    # With Xcode's debug dylib enabled the executable itself is just a stub.
    images = [app / 'Wharf']
    if os.path.lexists(app / 'Wharf.debug.dylib'):
        images.append(app / 'Wharf.debug.dylib')
    hashes = [digest(path) for path in images]
    require(all(size for size, _ in hashes))
    return [sha for _, sha in hashes]


def preferences(path):
    return plistlib.loads(regular(path).read_bytes()) if os.path.lexists(path) else {}


def configured(prefs):
    return all(prefs.get(key) == value for key, value in DEFAULTS.items())


def set_defaults(device, data, path):
    directory(data, 'Library')
    path.parent.mkdir(exist_ok=True)
    directory(path.parent)
    preferences(path)  # Refuse a link or invalid existing plist before any writes.
    env = dict(os.environ, SIMCTL_CHILD_CFFIXED_USER_HOME=str(data), SIMCTL_CHILD_HOME=str(data))
    for key, value in DEFAULTS.items():
        try:
            simctl('spawn', device, 'defaults', 'write', APP, key, '-string', value, env=env)
        except subprocess.CalledProcessError:
            break  # Fall back to the same sandbox merge as for a misdirected write.

    # Some runtimes route the unsandboxed defaults tool to a different domain.
    # Merge into the actual application plist while the old process is stopped.
    prefs = preferences(path)
    if not configured(prefs):
        prefs.update(DEFAULTS)
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
            plistlib.dump(prefs, tmp, fmt=plistlib.FMT_BINARY)
        os.replace(tmp.name, path)


def guest(identifier):
    # Connection's optional S3 bucket and region are omitted by JSONEncoder for SMB.
    return {'id': identifier, 'name': 'Harbour Guest', 'service': 'smb', 'address': 'harbour.invalid',
            'port': 445, 'user': '', 'share': 'Public', 'startFolder': '', 'guest': True,
            'usesPrivateKey': False, 'hostKey': '', 'fingerprint': ''}


def read_json(path):
    return json.loads(regular(path).read_bytes())


def verify_json(actual, expected):
    # Preserve JSON type distinctions (in particular false vs 0) but not key order.
    require(json.dumps(actual, sort_keys=True) == json.dumps(expected, sort_keys=True))


def create_marker(root, tree):
    require(not any(Path(name).name.casefold() == 'carryover.txt' for name in tree))
    marker = b'Wharf-' + secrets.token_hex(16).encode('ascii')
    archive = root / 'Archive'
    archive.mkdir()  # Exclusive, including on a case-insensitive volume.
    directory(archive)
    with (root / MARKER).open('xb') as stream:
        stream.write(marker)
    tree['Archive'] = None
    tree[MARKER] = [len(marker), hashlib.sha256(marker).hexdigest()]


def main():
    global phase, stage
    require(len(sys.argv) == 4 and sys.argv[1] in PHASES)
    phase, device = sys.argv[1:3]
    require(str(uuid.UUID(device)) == device.lower())
    private = directory(Path(sys.argv[3]))
    index = PHASES.index(phase)
    old = index < PHASES.index('installed')

    stage = 'ORDER'
    output = private / f'store-{phase}.json'
    require(not os.path.lexists(output))
    state = read_json(private / f'store-{PHASES[index-1]}.json') if index else {'device': device}
    require(state['device'] == device)

    stage = 'CONTAINERS'
    app = container(device, 'app')
    group = container(device, GROUP)
    data = container(device, 'data')
    group_id = str(uuid.UUID(group.name))
    if phase == 'ready':
        state['group'] = group_id
    require(group_id == state['group'])
    root = group / 'Wharf'
    # Both builds prefer the legacy folder if both roots exist.
    if os.path.lexists(data / 'Documents'):
        require(not os.path.lexists(directory(data, 'Documents') / 'Wharf'))

    stage = 'BINARY'
    images = binaries(app, old)
    if phase == 'ready':
        state['old'] = images
    if phase == 'installed':
        require(images[-1] != state['old'][-1])
        state['candidate'] = images
    require(images == state['old' if old else 'candidate'])

    if phase == 'ready':
        stage = 'FIXTURES'
        state['tree'] = wait_for_fixtures(root)
    else:
        stage = 'CONTENTS'
        require(inventory(root) == state['tree'])
        stage = 'STORAGE'
        support = directory(data, 'Library', 'Application Support', 'Wharf')
        saved = support / 'connections.json'
        shared = group / 'share-places.json'
        plist = data / 'Library' / 'Preferences' / (APP + '.plist')

        if phase == 'seed':
            stage = 'COLLISION'
            require(not os.path.lexists(saved) and read_json(shared)['connections'] == [])
            stage = 'MARKER'
            create_marker(root, state['tree'])
            require(inventory(root) == state['tree'])
            stage = 'CONNECTION'
            state['guest'] = str(uuid.uuid4()).upper()
            with saved.open('x', encoding='utf-8') as stream:
                json.dump([guest(state['guest'])], stream)

        stage = 'DEFAULTS'
        if phase == 'seed':
            set_defaults(device, data, plist)
        directory(data, 'Library', 'Preferences')
        require(configured(preferences(plist)))
        stage = 'CONNECTION'
        connection = guest(state['guest'])
        verify_json(read_json(saved), [connection])
        # Only the app writes this second representation, after decoding the first.
        stage = 'PROJECTION'
        expected = [] if phase == 'seed' else [{'connection': connection, 'needsApp': False}]
        verify_json(read_json(shared)['connections'], expected)
        stamp = shared.lstat()
        revision = [stamp.st_ino, stamp.st_mtime_ns]
        if phase in ('baseline', 'old-relaunch', 'launch', 'relaunch'):
            require(revision != state['revision'])
        state['revision'] = revision

    if phase == 'ui':
        stage = 'OPEN'
        log = regular(private / 'ui.log').read_bytes()
        opened = re.findall(rb'\bWHARF_STORE_OPEN ([0-9a-f]{64})\b', log)
        require(set(opened) == {state['tree'][MARKER][1].encode('ascii')})

    # Exclusive checkpoints: baseline has passed the first normal launch and
    # must already match the seed. No subsequent pass can rebase the manifest.
    stage = 'CHECKPOINT'
    sizes = [entry[0] for entry in state['tree'].values() if entry is not None]
    state['files'], state['bytes'] = len(sizes), sum(sizes)
    with output.open('x', encoding='utf-8') as stream:
        json.dump(state, stream)
    print(f'STORE phase={phase} files={len(sizes)} bytes={sum(sizes)}')


if __name__ == '__main__':
    os.umask(0o077)
    phase, stage = 'invalid', 'ARGUMENTS'
    try:
        main()
    except Exception:
        print(f'STORE phase={phase} error={stage}')
        sys.exit(1)
