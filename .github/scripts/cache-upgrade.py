#!/usr/bin/env -S python3 -I -B
"""Public push only. Run from a reviewed, linear checkout deep enough to include BASE.
Prerequisites on this runner: Engine/build-library.sh and the pinned SwiftPM checkouts
in $RUNNER_TEMP/WharfDD/SourcePackages (the existing focused build's package path).
No fetch, signing, test runner, artifacts or logs. Never use an existing simulator.
"""
from functools import lru_cache
import json
import os
from pathlib import Path
import plistlib
import resource
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import uuid

BASE = 'b0017aefeb1a89d06472bffd90a4cd10747bd629'
PINS = 'Wharf.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
SOURCES = ('Wharf', 'Wharf.xcodeproj', 'Shared', 'Bridge', 'Support', 'Packages', 'ShareExtension',
           'LyricActivityShared', 'WharfLyricsActivity', 'WharfTests', 'HomeShareCaptures')
HELPER = '.github/scripts/store-state.py'
PROBE = '.github/scripts/CacheUpgradeProbe.swift'
PHASE = 'checkout'


def require(value):
    if not value:
        raise ValueError


def run(*args, cwd=None, timeout=90, child=None, discard=False):
    # Do not propagate a workflow token, signing settings, simulator overrides,
    # developer fixtures or credential variables to tools or to the app.
    env = {k: os.environ[k] for k in ('PATH', 'DEVELOPER_DIR', 'USER', 'HOME', 'TMPDIR', 'LOGNAME', 'LANG')
           if k in os.environ}
    env.update(GIT_NO_REPLACE_OBJECTS='1', GIT_NO_LAZY_FETCH='1', GIT_ALLOW_PROTOCOL='file', GIT_TERMINAL_PROMPT='0')
    if child:
        env.update({'SIMCTL_CHILD_' + k: v for k, v in child.items()})
    result = subprocess.run(args, cwd=cwd, env=env, timeout=timeout, check=True,
                            stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL if discard else subprocess.PIPE)
    return (result.stdout or b'').decode().strip()


def git(*args, **kwargs):
    return run('git', *args, **kwargs)


def check_source():
    require(sys.platform == 'darwin' and len(sys.argv) == 1)
    env = os.environ
    require(env['GITHUB_EVENT_NAME'] == 'push' and env['GITHUB_REPOSITORY'] == 'iebb/wharf'
            and env['GITHUB_REF'] == 'refs/heads/ci/wharf-public-6463'
            and env['RUNNER_ENVIRONMENT'] == 'github-hosted')
    require(json.loads(Path(env['GITHUB_EVENT_PATH']).read_bytes())['repository']['private'] is False)
    head = git('rev-parse', '--verify', 'HEAD^{commit}')
    require(head == env['GITHUB_SHA'] and head != BASE and git('rev-parse', BASE + '^{commit}') == BASE)
    git('merge-base', '--is-ancestor', BASE, head)
    require(not git('rev-list', '--merges', '-1', BASE + '..' + head))
    git('diff', '--quiet', 'HEAD', '--')
    require(git('rev-parse', head + ':Wharf') != git('rev-parse', BASE + ':Wharf'))
    # Reuse only the freshly built normal simulator slice, never a QA archive.
    git('diff', '--quiet', BASE, head, '--', 'Engine', 'Bridge', PINS, HELPER, 'Support',
        'Shared/SharedContainer.swift', 'Shared/KeychainStore.swift', 'Wharf/TelegramAppIdentity.swift',
        'Wharf/TelegramCredentialProvider.swift')
    require(not git('ls-tree', '-r', head, '--', 'Wharf/Generated'))
    project = git('show', head + ':Wharf.xcodeproj/project.pbxproj')
    require('DEVELOPMENT_TEAM' not in project and 'PROVISIONING_PROFILE' not in project)
    for path in (HELPER, PROBE, '.github/scripts/cache-upgrade.py'):
        require(git('hash-object', '--no-filters', path) == git('rev-parse', head + ':' + path))
    return head


def dependencies(temp, store):
    require(run('xcodebuild', '-version').splitlines()[0] == 'Xcode 27.2')
    out = store.directory(Path('Engine'), 'out')
    engine = store.regular(store.directory(out, 'iphonesimulator') / 'libwharf.a')
    receipt = store.read_json(out / 'fork-verification.json')['slices']['iphonesimulator']
    size, digest = store.digest(engine)
    require(size > 0 and digest == receipt['archiveSHA256'])
    packages = store.directory(temp, 'WharfDD', 'SourcePackages')
    checkouts = {p.name.lower(): p for p in store.directory(packages, 'checkouts').iterdir()}
    for pin in store.read_json(Path(PINS))['pins']:
        repo = store.directory(checkouts[pin['identity'].lower()])
        require(git('rev-parse', 'HEAD', cwd=repo) == pin['state']['revision'])
        git('diff', '--quiet', 'HEAD', '--', cwd=repo)
    return engine, packages


def instrument(src, original):
    # These edits exist only in the two throwaway git archives. Keep the real
    # AppModel, main window, data roots, authentication and persistence intact.
    probe = src / 'Wharf' / Path(PROBE).name
    require(not probe.exists())
    shutil.copyfile(PROBE, probe)
    main = src / 'Wharf/WharfApp.swift'
    text = main.read_text()
    anchor = '.task { model.startTransferPolling() }'
    require(text.count(anchor) == 1)
    main.write_text(text.replace(anchor, anchor + '\n        .task { await CacheUpgradeProbe.run(model) }'))

    # An attempted dispatch or reservation must fail even if it would later
    # be cancelled, denied, or cleaned up before the disk checkpoint. Exit
    # before any I/O. Missing or changed hook sites require another review.
    # This transfer can gain a trailing argument in the candidate. Pin its
    # unique first statements there rather than searching for a parameter
    # suffix that may have moved. Both insert before the cancellation check.
    declaration = 'func startTransfer(action: String, name: String, source: LocationRef, sourceDirectory: String,'
    body = ('try Task.checkCancellation()\n        if let prior {\n'
            '            guard canRetry(prior), prior.source == source, prior.sourcePath == sourcePath, prior.name == name,')
    transfer = (src / 'Wharf/AppModel.swift').read_text()
    require(transfer.count(declaration) == 1 and transfer.count(body) == 1)
    poll = '                await self.refreshTransfers()\n                if Task.isCancelled { return }'
    require(transfer.count(poll) == 1)
    (src / 'Wharf/AppModel.swift').write_text(transfer.replace(poll, poll + '\n                CacheUpgradeProbe.polled = true'))
    require(transfer.split(declaration, 1)[1].split('{', 1)[1].startswith('\n        ' + body))
    gates = {
        'Shared/EngineClient.swift': [
            'static func call(_ request: EngineRequest) async throws -> EngineResponse {',
            'private static func dispatch(_ text: String, permitToken: UInt64? = nil) throws -> EngineResponse {'],
        'Wharf/AppModel.swift': ['expectedTelegramAccountID: Int64? = nil) async throws {' if original else body],
        'Wharf/OfflinePlaybackStore.swift': ['guard active == nil else { throw OfflinePlaybackStoreError.busy }'],
        'Packages/WharfTelegram/Sources/WharfTelegram/TelegramService.swift': [
            ('func performRead<T: Sendable>(accountID: Int64?, _ operation: (UploadOwner?) async throws -> T) async throws -> T {'
             if original else 'func performRead<T: Sendable>(accountID: Int64?, media: TelegramMediaID? = nil,\n                                  _ operation: (UploadOwner?) async throws -> T) async throws -> T {'),
            'func connection(_ dc: Int32, uploadOwner: UploadOwner? = nil) async throws -> Connection {'],
    }
    stop = 'if ProcessInfo.processInfo.environment["WHARF_UPGRADE_CHECK"] != nil { Darwin._exit(70) }'
    for path, anchors in gates.items():
        file = src / path
        text = file.read_text()
        for anchor in anchors:
            require(text.count(anchor) == 1)
            lines = [anchor, stop] if anchor.endswith('{') else [stop, anchor]
            text = text.replace(anchor, '\n        '.join(lines))
        file.write_text(text if 'import Darwin\n' in text else 'import Darwin\n' + text)


def build(lab, rev, device, engine, packages):
    original = rev == BASE
    src = lab / ('original' if original else 'candidate')
    src.mkdir()
    archive = lab / 'sources.tar'
    git('archive', '--format=tar', '-o', archive, rev, '--', *SOURCES)
    run('tar', '-xf', archive, '-C', src)
    archive.unlink()
    require(not any(p.is_symlink() for p in src.rglob('*')))
    instrument(src, original)
    lib = src / 'Engine/out/iphonesimulator'
    lib.mkdir(parents=True)
    shutil.copyfile(engine, lib / engine.name)
    dd = lab / (src.name + '-DD')
    conditions = 'WHARF_UPGRADE_CHECK' + (' WHARF_UPGRADE_SEED' if original else '')
    run('xcodebuild', 'build', '-quiet', '-project', 'Wharf.xcodeproj', '-scheme', 'Wharf',
        '-configuration', 'Debug', '-jobs', '3', '-destination', 'platform=iOS Simulator,id=' + device,
        '-derivedDataPath', dd, '-clonedSourcePackagesDirPath', packages, '-scmProvider', 'system',
        '-disableAutomaticPackageResolution', '-onlyUsePackageVersionsFromResolvedFile', '-skipPackageUpdates',
        # Use only Xcode's local simulator identity, never a team, profile or certificate.
        'CODE_SIGN_IDENTITY=-', 'DEVELOPMENT_TEAM=',
        'WHARF_SIM_APP_SWIFT_CONDITION=' + conditions, cwd=src, timeout=2700, discard=True)
    require((src / PINS).read_bytes() == Path(PINS).read_bytes())
    # Keep only the app, not two sets of package and compiler intermediates.
    app = (dd / 'Build/Products/Debug-iphonesimulator/Wharf.app').rename(src / 'Wharf.app')
    shutil.rmtree(dd)
    return app


def sim(action, device, *args, **kwargs):
    kwargs.setdefault('timeout', 300)
    return run('xcrun', 'simctl', action, device, *args, **kwargs)


@lru_cache(maxsize=1)
def device_root(device):
    # Pin this freshly created simulator once, before either build. Never use
    # another booted device, a name, a stale path, or a guessed directory.
    devices = json.loads(run('xcrun', 'simctl', 'list', 'devices', '-j', timeout=300))['devices']
    match, = (row for row in devices['com.apple.CoreSimulator.SimRuntime.iOS-27-2']
              if row['udid'].upper() == device.upper() and row['isAvailable'] and row['state'] == 'Booted')
    path = Path(match['dataPath'])
    require(path.is_absolute() and '..' not in path.parts)
    base = path.resolve(strict=True)
    require(base.is_dir() and base.name == 'data' and base.parent.name.upper() == device.upper())
    return base


def container(store, device, kind):
    base = device_root(device)
    deadline = time.monotonic() + 30
    while True:
        try:
            path = Path(sim('get_app_container', device, store.APP, kind))
            require(path.is_absolute() and '..' not in path.parts)
            actual = path.resolve(strict=True)
            require(actual != base and base in actual.parents)
            store.directory(path)
            return store.directory(base, *actual.relative_to(base).parts)
        except (FileNotFoundError, subprocess.CalledProcessError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(.3)


def image(store, app):
    info = plistlib.loads(store.regular(app / 'Info.plist').read_bytes())
    require(info['CFBundleIdentifier'] == store.APP and info['WharfAppGroup'] == store.GROUP
            and info['CFBundleExecutable'] == 'Wharf' and info['DTPlatformName'] == 'iphonesimulator'
            and not os.path.lexists(app / 'embedded.mobileprovision'))
    images = [store.digest(app / 'Wharf')]
    if os.path.lexists(app / 'Wharf.debug.dylib'):
        images.append(store.digest(app / 'Wharf.debug.dylib'))
    require(all(size > 0 for size, _ in images))
    return images


def launch(store, device, seed=False):
    nonce = str(uuid.uuid4())
    data = container(store, device, 'data')
    receipt = data / 'Library/Caches' / ('upgrade-' + nonce)
    require(not os.path.lexists(receipt))
    child = {'WHARF_UPGRADE_CHECK': nonce}
    if seed:
        child['WHARF_UPGRADE_SEED'] = '1'
    pid = int(sim('launch', device, store.APP, child=child).rsplit(':', 1)[1])
    require(pid > 1)
    deadline = time.monotonic() + 180
    while not receipt.exists():
        os.kill(pid, 0)
        require(time.monotonic() < deadline)
        time.sleep(.2)
    value = store.regular(receipt).read_bytes()
    if len(value) == 1 and value[0] > 1:
        print('Upgrade probe failed at line ' + str(value[0]), flush=True)
    require(value == b'\x01')
    if seed:
        # Wait read-only for the OLD installation's own asynchronous defaults
        # flush. Neither synthesize defaults nor rebase the comparison later.
        folder = store.directory(data, 'Library', 'Application Support', 'Wharf')
        place, = store.read_json(folder / 'connections.json')
        end = time.monotonic() + 120
        while True:
            os.kill(pid, 0)
            settings = store.preferences(data / 'Library/Preferences' / (store.APP + '.plist'))
            limit = settings.get('offlinePlaybackCacheLimitBytes')
            if (type(limit) is int and limit == 0 and store.configured(settings)
                    and settings.get('telegram.folderTab.' + place['id']) == '3'):
                break
            require(time.monotonic() < end)
            time.sleep(.5)
        print('Upgrade checkpoint: original preferences persisted', flush=True)
    time.sleep(1)
    os.kill(pid, 0)
    sim('terminate', device, store.APP, discard=True)
    deadline = time.monotonic() + 15
    while True:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            break
        require(time.monotonic() < deadline)
        time.sleep(.2)


def snapshot(store, device, expected):
    # Compare against the original seed every time, including after install
    # but BEFORE the candidate's first process. Never repair or re-seed.
    require(image(store, container(store, device, 'app')) == expected)
    data = container(store, device, 'data')
    support = store.directory(data, 'Library', 'Application Support', 'Wharf')
    caches = store.directory(data, 'Library', 'Caches')
    prefs = store.preferences(store.directory(data, 'Library', 'Preferences') / (store.APP + '.plist'))
    limit = prefs.get('offlinePlaybackCacheLimitBytes')
    require(type(limit) is int and limit == 0 and store.configured(prefs))
    connections = store.read_json(support / 'connections.json')
    place, = connections
    require(place['service'] == 'telegram' and place['user'] == '42'
            and prefs.get('telegram.folderTab.' + place['id']) == '3')
    job, interrupted = store.read_json(support / 'transfers.json')
    require(interrupted['state'] == 'failed' and interrupted['intent'] == 'download')
    require(job['state'] == 'completed' and job['intent'] == 'download')
    retained = store.inventory(support)
    for path in ('LocalPlaylists/playlists-v1.json', 'MediaHistory/recent-v1.json'):
        require(retained[path][0] > 0)
    folders = store.inventory(store.directory(caches, 'TelegramFolders'))
    require(folders[place['id'] + '.json'][0] > 0)
    require(store.inventory(store.directory(caches, 'Wharf', 'OfflinePlayback')) == {'.staging': None, 'entries': None})

    # Use the real root chosen by the app. Unsigned simulator runtimes may
    # lack group entitlements and use the app's normal Documents fallback.
    docs = store.directory(data, 'Documents')
    group_id = None
    if os.path.lexists(docs / 'Wharf'):
        root = store.directory(docs, 'Wharf')
    else:
        group = container(store, device, store.GROUP)
        group_id = uuid.UUID(group.name)
        shared = store.read_json(group / 'share-places.json')
        store.verify_json(shared['connections'], [{'connection': place, 'needsApp': False}])
        root = store.directory(group, 'Wharf')
    files = store.inventory(root)
    require(files[store.MARKER][0] == 36 and files['Tone.m4a'][0] > 0 and files['Archive/Empty'] is None)
    return group_id, files, retained, folders


def exercise(store, device, original, candidate):
    global PHASE
    old, new = image(store, original), image(store, candidate)
    require(old[-1] != new[-1])
    PHASE = 'ready for install'
    sim('bootstatus', device, timeout=600, discard=True)
    PHASE = 'original install'
    sim('install', device, original, timeout=600, discard=True)
    print('Upgrade checkpoint: original installed', flush=True)
    PHASE = 'original app container'
    installed = container(store, device, 'app')
    PHASE = 'original app identity'
    require(image(store, installed) == old)
    print('Upgrade checkpoint: original identity verified', flush=True)
    PHASE = 'seed'
    launch(store, device, seed=True)
    PHASE = 'seed snapshot'
    baseline = snapshot(store, device, old)
    PHASE = 'baseline'
    launch(store, device)
    PHASE = 'baseline snapshot'
    require(snapshot(store, device, old) == baseline)
    print('Upgrade checkpoint: original data verified across relaunch', flush=True)
    PHASE = 'in-place install'
    sim('install', device, candidate, timeout=600, discard=True)
    PHASE = 'candidate identity and data before launch'
    require(snapshot(store, device, new) == baseline)
    print('Upgrade checkpoint: in-place install and data verified', flush=True)
    for PHASE in ('first launch', 'cold relaunch'):
        launch(store, device)
        PHASE += ' snapshot'
        require(snapshot(store, device, new) == baseline)
    return baseline[0] is not None


def main():
    global PHASE
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    head = check_source()
    print('Upgrade checkpoint: pinned original and linear public history verified before builds', flush=True)
    store = SimpleNamespace(**runpy.run_path(HELPER))
    temp = store.directory(Path(os.environ['RUNNER_TEMP']))
    PHASE = 'prerequisites'
    engine, staged = dependencies(temp, store)
    with tempfile.TemporaryDirectory(dir=temp, prefix='upgrade-') as root:
        # Xcode updates workspace-state.json for the local package. Never
        # redirect another check's SwiftPM workspace into a temporary archive.
        packages = Path(root) / 'SourcePackages'
        run('cp', '-R', staged, packages, timeout=300)
        PHASE = 'simulator'
        device = run('xcrun', 'simctl', 'create', 'WharfUpgrade', 'com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro',
                     'com.apple.CoreSimulator.SimRuntime.iOS-27-2')
        require(str(uuid.UUID(device)) == device.lower())
        try:
            PHASE = 'simulator boot'
            sim('boot', device, discard=True)
            PHASE = 'simulator ready'
            sim('bootstatus', device, timeout=600, discard=True)
            print('Upgrade checkpoint: simulator ready', flush=True)
            PHASE = 'booted device lookup'
            device_root(device)
            print('Upgrade checkpoint: device and data root verified before builds', flush=True)
            PHASE = 'original build'
            original = build(Path(root), BASE, device, engine, packages)
            PHASE = 'candidate build'
            candidate = build(Path(root), head, device, engine, packages)
            group = exercise(store, device, original, candidate)
            PHASE = 'cleanup'
        finally:
            cleaning = sys.exc_info()[0] is None
            errors = False
            for action in ('shutdown', 'delete'):
                try:
                    sim(action, device, discard=True)
                except Exception:
                    errors = True
            if cleaning:
                require(not errors)
    print('Upgrade passed: 2 candidate launches, 0 unexpected transfers, retained state matched; ' +
          ('group root' if group else 'Documents fallback'))


def stop(*_):
    raise InterruptedError


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, stop)
    try:
        main()
    except (Exception, KeyboardInterrupt) as failure:
        # Only this script's own line numbers, not exception messages or paths.
        frame = failure.__traceback__
        lines = []
        while frame:
            if frame.tb_frame.f_code.co_filename == __file__:
                lines.append(str(frame.tb_lineno))
            frame = frame.tb_next
        reason = ('timeout' if isinstance(failure, subprocess.TimeoutExpired) else
                  'command exit ' + str(failure.returncode) if isinstance(failure, subprocess.CalledProcessError) else
                  'file error ' + str(failure.errno) if isinstance(failure, OSError) else 'validation')
        print('Upgrade failed: ' + PHASE + ' at ' + ','.join(lines) + ' (' + reason + ')')
        sys.exit(1)
