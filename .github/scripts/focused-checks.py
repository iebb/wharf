"""Run only the requested synthetic suites. Never publish test logs or result bundles."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
from urllib.parse import unquote

TOPIC = os.environ['TOPIC']
TEMP = Path(os.environ['RUNNER_TEMP'])
SUITES = {
    'Directory': {
        'app': ('TelegramDirectoryRequestsTests', 'TelegramFolderTabsTests', 'A11yTelegramTests',
                'TelegramChatListTests', 'TelegramMusicCoverTests', 'TelegramAdapterTests', 'LocalEmbeddedCoverTests'),
        'ui': ('TelegramDirectoryScreens', 'TelegramSongScreens'),
    },
    'Playlist': {
        'app': ('PlayerSectionTests',),
        'ui': ('LocalPlaylistScreens',),
    },
}


MESSAGE = json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_bytes())['head_commit']['message']
PLAYER_ONLY = TOPIC == 'Playlist' and MESSAGE.startswith('Playlist checks: [player-only] [no-app]')
PLAYER_METHODS = {'testOpeningPlayer': 'L', 'testOpeningPlayerXXXL': 'XXXL'}
SEARCH_PREFIX = 'Playlist checks: [cached-search]'
CACHED_SEARCH = TOPIC == 'Playlist' and MESSAGE.startswith(SEARCH_PREFIX)
SEARCH_METHODS = {
    'testSearch100': {f'CachedSearch-100-{stage}' for stage in ('01-entry', '03-title', '04-empty', '05-cleared')},
    'testSearch135': {'CachedSearch-135-01-entry', 'CachedSearch-135-03-title', 'CachedSearch-135-04-empty'},
    'testClear100': {'CachedSearch-100-02-artist'},
    'testClear135': {'CachedSearch-135-02-artist'},
    'testRemove100': {'CachedSearch-100-06-confirm', 'CachedSearch-100-07-removed'},
    'testRemove135': {'CachedSearch-135-05-submitted', 'CachedSearch-135-07-last'},
    'testPlayback100': {'CachedSearch-100-08-playing'},
}
DOWNLOAD_PREFIX = 'Playlist checks: [lyrics-download]'
LYRICS_DOWNLOAD = TOPIC == 'LyricsDownload' and MESSAGE == DOWNLOAD_PREFIX
DOWNLOAD_METHODS = {'DownloadLyricsChecks': {'testCancelRetrySyncRemoveAndReopen': set()}}
LYRICS_PREFIX = 'Playlist checks: [lyrics-offline]'
LYRICS_OFFLINE = TOPIC == 'Lyrics' and MESSAGE == LYRICS_PREFIX
LYRICS_METHODS = {
    'OfflineLyricsScreens': {
        'testSavedTimingAcrossRelaunch': {'Lyrics-01-First', 'Lyrics-02-Second', 'Lyrics-03-Original',
                                          'Lyrics-04-Literal', 'Lyrics-05-Reopened'},
        'testSameNameReplacement': {'Lyrics-06-Replacement'},
    },
}
COPY_PREFIX = 'Playlist checks: [copy-playlist]'
COPY_PLAYLIST = TOPIC == 'Playlist' and MESSAGE.startswith(COPY_PREFIX)
COPY_COUNTS = {'CopyDestinationTests': 4, 'FilePlaylistTests': 4}
COPY_METHODS = {
    'CopyDestinationScreens': {
        'testCopy100': {'Copy-100-01-empty', 'Copy-100-02-copied'},
        'testCopy135': {'Copy-135-01-empty'},
        'testBrowse100': {'Copy-100-03-populated', 'Copy-100-04-created', 'Copy-100-05-locations'},
        'testConflict100': {'Copy-100-06-conflict'},
        'testReadOnly100': {'Copy-100-07-read-only'},
        'testDocument100': {'Copy-100-08-document'},
    },
    'TelegramSongMenuScreens': {
        'testUnplayedTelegramSongMenu': {'Playlist-TelegramChatMenu', 'Playlist-TelegramChatDraft',
                                         'Playlist-TelegramChatProtected'},
    },
    'FilePlaylistScreens': {
        'testFileMenuFirstPlaylistAndDuplicate': {'Playlist-FileMenu', 'Playlist-FirstTrack', 'Playlist-Saved',
                                                  'Playlist-AlreadyAdded'},
        'testGridExistingPlaylistAndColdReplay': {'Playlist-GridMenu', 'Playlist-Existing', 'Playlist-Relaunch',
                                                  'Playlist-Root45s', 'Playlist-Archive15s'},
        'testCopyPlaylistCancel': {'Playlist-CopyDraft', 'Playlist-CopyRestored'},
        'testCopyPlaylistSave': {'Playlist-CopySaved', 'Playlist-EmptyFolder', 'Playlist-CopyRelaunch'},
        'testNonMusicFile': {'Playlist-TextMenu'},
        'testTelegramPlayerSongMenu': {'Playlist-TelegramMenu', 'Playlist-TelegramDraft', 'Playlist-TelegramQueue',
                                       'Playlist-ProtectedMenu'},
    },
}
CACHE = TOPIC == 'Playlist' and MESSAGE.startswith('Playlist checks: [cache]')
COMBINED = TOPIC == 'Playlist' and MESSAGE.startswith('Playlist checks: [combined] [music]')
MUSIC = COMBINED or (TOPIC == 'Directory' and MESSAGE.startswith('Directory checks: [music]'))
RETAINED = MUSIC and '[retained]' in MESSAGE
PLAY = MUSIC and '[play]' in MESSAGE
CONTROL = MUSIC and '[compare]' in MESSAGE and sys.argv[1:] == ['control']
ALLOWED = CONTROL or MUSIC and '[allowed]' in MESSAGE
SAVES = MUSIC and '[saves]' in MESSAGE and not CONTROL
SAVE_METHODS = {
    'TelegramMusicCacheTests': (
        'playPlaylistAddAndUnplayedQueueEntriesNeverStartCacheTransfers()',
        'exactExportVerifiedReadbackAndDuplicateAcrossProjections()',
        'newlyRestrictedReadRetiresPreviousRendition()',
        'refusedMissingOrChangedReleaseNeverPublishes()',
        'completeButShorterRecordingNeverPublishes()',
        'invalidAudioAndSameLengthStageCorruptionNeverPublish()',
    ),
    'TelegramMusicDownloadTests': (
        'exactSelectionThroughKeepBothQueueAndColdLocalReadback()',
        'revalidatesAfterStagingAndNeverOverwrites(_:)',
        'damagedBytesAreNotMusicEvenWithMatchingSizeAndTitle()',
    ),
}
COLD = CACHE or (MUSIC and sys.argv[1:] == ['cold'])
# The same per-suite allowlist drives UI selection and attachment validation.
FRAME_METHODS = {}
STRICT_SELECTION = COPY_PLAYLIST or LYRICS_OFFLINE or LYRICS_DOWNLOAD
if LYRICS_DOWNLOAD:
    FRAME_METHODS = DOWNLOAD_METHODS
    SUITES[TOPIC] = {'app': (), 'ui': tuple(FRAME_METHODS)}
elif LYRICS_OFFLINE:
    FRAME_METHODS = LYRICS_METHODS
    SUITES[TOPIC] = {'app': (), 'ui': tuple(FRAME_METHODS)}
elif COPY_PLAYLIST:
    # The workflow runs app and UI independently. A repair push can narrow
    # both lanes to one feature and use the existing lane exclusions.
    scopes = {'[copy-only]': 'CopyDestination', '[playlist-only]': 'FilePlaylist'}
    suffix = MESSAGE[len(COPY_PREFIX):]
    tokens = [word for word in suffix.split() if '[' in word or ']' in word]
    flags = set(tokens)
    only = scopes.keys() & flags
    if ((suffix and not suffix[0].isspace()) or len(only) > 1 or len(flags) != len(tokens)
            or flags - only - {'[no-app]', '[no-ui]'}):
        raise SystemExit('Unexpected copy and playlist selection')
    SUITES[TOPIC] = {'app': tuple(COPY_COUNTS), 'ui': tuple(COPY_METHODS)}
    if only:
        scope = scopes[only.pop()]
        SUITES[TOPIC] = {'app': (scope + 'Tests',), 'ui': (scope + 'Screens',)}
    FRAME_METHODS = COPY_METHODS
elif CACHED_SEARCH:
    FRAME_METHODS = {'CachedMusicSearchScreens': SEARCH_METHODS}
    SUITES[TOPIC] = {
        'app': ('CachedMusicSearchTests',),
        'ui': ('CachedMusicSearchScreens',),
    }
if MUSIC:
    SUITES[TOPIC] = {
        'app': ('PlayerSectionTests', 'TelegramMusicCacheTests', 'TelegramMusicOwnerTests',
                'TelegramMusicDownloadTests', 'CachedMusicReleaseUITests'),
        'ui': ('LocalPlaylistScreens',),
    }
if ALLOWED or SAVES:
    SUITES[TOPIC]['app'] = tuple(SAVE_METHODS)
if RETAINED or PLAY:
    SUITES[TOPIC]['app'] = ('TelegramMusicCacheTests',)
if COLD:
    SUITES[TOPIC] = {
        'app': ('TelegramMusicCacheTests', 'TelegramMusicOwnerTests', 'TelegramMusicDownloadTests', 'CachedMusicReleaseUITests'),
        'ui': ('OfflineMusicScreens',),
    }


def build(*args):
    # Only the build phase may feed the existing public compiler diagnostic filter.
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode:
        diagnostics = subprocess.run(['bash', '.github/scripts/wifi-guards.sh', 'compile'], input=result.stdout,
                                     stdout=subprocess.PIPE if FRAME_METHODS else None, stderr=subprocess.DEVNULL)
        if FRAME_METHODS:
            # Only the filter's fixed categories and tracked coordinates, not its word summaries.
            for line in diagnostics.stdout.decode('ascii', errors='replace').splitlines():
                if re.fullmatch(r'(?:[A-Za-z0-9_+-]+\.(?:swift|go|h):[0-9]{1,7}(?::[0-9]{1,7})?: )?'
                                r'(?:fatal )?error: [a-z -]{1,64}', line):
                    print(line, flush=True)
        raise SystemExit('Compilation failed')


def chat_counts(output):
    # Publish only whole probe records, rebuilding every field from fixed names and integers.
    labels = ('cold + concurrent', 'separate discovery', 'warm + tab return', 'one next + replay',
              'empty first + return', 'later match + tab switch', 'intentional archive + reuse',
              '100 named + return', 'remaining named', 'mixed + shared partial', 'only missing named',
              'wait + time advance', 'manual double retry', 'failed + successful refresh',
              'account + session changes', 'stationary cursor', 'engine')
    methods = ('getDialogs', 'getPeerDialogs', 'getDialogFilters', 'getUsers', 'getFile', 'getHistory',
               'getReplies', 'search', 'getMessages', 'channelMessages', 'getForumTopics', 'getForumTopicsByID', 'other')
    pattern = re.compile(r'Chat list ([a-z0-9 +]{1,40}): ' + ' '.join(key + r'=([0-9]{1,4})' for key in methods))
    records = {}
    for line in output.decode('ascii', errors='replace').splitlines():
        hit = pattern.fullmatch(line)
        if hit and hit[1] in labels:
            records[hit[1]] = list(map(int, hit.groups()[1:]))
    for label in labels:
        if label in records:
            print(f'Chat list {label}: ' + ' '.join(f'{key}={n}' for key, n in zip(methods, records[label])))
    print(f'Chat list aggregates: {len(records)}/{len(labels)}')
    return len(records) == len(labels)


def failure_locations(output, files):
    # No assertion values, paths, titles, or unvalidated text from the test process.
    locations = set()
    for line in output.decode('ascii', errors='replace').splitlines():
        if not re.search(r'(?i)recorded an issue|error:|failed|failure', line):
            continue
        for name, number in re.findall(r'\b([A-Za-z0-9_]{1,64}\.swift):([1-9][0-9]{0,4})\b', line):
            if name in files:
                locations.add((name, int(number)))
    for name, number in sorted(locations)[:24]:
        print(f'Test failure: {name}:{number}')


def package():
    if MUSIC and '[cancel]' in MESSAGE:
        # Only the unfinished cancellation matrix; other permissions already passed.
        options = ['--package-path', 'Packages/WharfTelegram', '--disable-automatic-resolution', '-j', '3']
        build('swift', 'build', '--build-tests', *options)
        tests = subprocess.run(['swift', 'test', '--skip-build', *options, '--filter',
                                'cancelledReplyRetiresOnlyCurrentLoginExports'], capture_output=True)
        output = tests.stdout + b'\n' + tests.stderr
        counts = re.findall(rb'Test run with (\d{1,6}) tests?(?: in \d+ suites?)? passed\b', output)
        if tests.returncode or not counts or int(counts[-1]) != 1:
            failure_locations(output, {'MusicExportTests.swift'})
            raise SystemExit('Permission cancellation matrix failed or incomplete')
        print('Permission cancellation: selected parameterized method passed')
        return
    if TOPIC != 'Directory':
        raise SystemExit('Unexpected package check')
    if MUSIC or '[export-only]' in MESSAGE:
        options = ['--package-path', 'Packages/WharfTelegram', '--disable-automatic-resolution', '-j', '3']
        build('swift', 'build', '--build-tests', *options)
        tests = subprocess.run(['swift', 'test', '--skip-build', *options, '--filter', 'MusicExportTests'], capture_output=True)
        output = tests.stdout + b'\n' + tests.stderr
        counts = re.findall(rb'Test run with (\d{1,6}) tests?(?: in \d+ suites?)? passed\b', output)
        if tests.returncode or not counts or int(counts[-1]) != 6:
            failure_locations(output, {'MusicExportTests.swift'})
            raise SystemExit('Telegram music export permission tests failed or incomplete')
        print('Music export: all six tests passed, including the nine cancellation and login combinations')
        return
    options = ['--package-path', 'Packages/WharfTelegram', '--disable-automatic-resolution', '-j', '3']
    build('swift', 'build', '--build-tests', *options)
    tests = subprocess.run(['swift', 'test', '--skip-build', *options], capture_output=True)
    output = tests.stdout + b'\n' + tests.stderr
    complete = chat_counts(output)
    if tests.returncode:
        tracked = subprocess.check_output(['git', 'ls-files', '-z', '--',
                                           'Packages/WharfTelegram/Tests/WharfTelegramTests/*.swift'],
                                          stderr=subprocess.DEVNULL)
        failure_locations(output, {Path(path).name for path in tracked.decode().split('\0')})
        raise SystemExit('WharfTelegram package tests failed')
    if not complete:
        raise SystemExit('Missing required chat list aggregates')

    # Swift Testing and XCTest each report a final count. Never print a case name or issue.
    def count(pattern):
        matches = re.findall(pattern, output)
        return int(matches[-1]) if matches else 0

    swift = count(rb'Test run with (\d{1,6}) tests?(?: in \d+ suites?)? passed\b')
    xctest = count(rb'Executed (\d{1,6}) tests?, with 0 failures?\b')
    if not (swift or xctest):
        raise SystemExit('Package checks failed or no passes confirmed')
    print(f'WharfTelegram: Swift Testing {swift}, XCTest {xctest} passed')


def verify(result, suites, target):
    def report(kind):
        return json.loads(subprocess.check_output(
            ['xcrun', 'xcresulttool', 'get', 'test-results', kind, '--path', result], stderr=subprocess.DEVNULL))

    passed = dict.fromkeys(suites, 0)
    other = dict.fromkeys(suites, 0)
    methods = {suite: set() for suite in suites}
    expanded = set()

    def visit(node, parents=frozenset()):
        kind = (node.get('nodeType') or '').lower()
        case = kind in ('test case', 'test case run')
        if case or kind == 'test suite':
            for key in ('nodeIdentifier', 'nodeIdentifierURL', 'name'):
                if STRICT_SELECTION and key == 'name':
                    continue  # Display titles are not identifiers.
                parts = (node.get(key) or '').split('/')
                if case:
                    parts = parts[:-1]
                    if STRICT_SELECTION and parts and parts[-1].removeprefix(target + '.') not in suites:
                        raise SystemExit('Unexpected focused suite')
                parents |= set(suites).intersection(part.removeprefix(target + '.') for part in parts)
        children = sum(visit(child, parents) for child in node.get('children') or [])
        if not case:
            return children
        if len(parents) != 1:
            raise SystemExit('Unexpected test suite')
        suite, = parents
        if PLAYER_ONLY or FRAME_METHODS:
            names = {unquote(node[key]).split('/')[-1].removesuffix('()')
                     for key in ('nodeIdentifier', 'nodeIdentifierURL') if node.get(key)}
            if PLAYER_ONLY and (children or len(names) != 1 or not names.issubset(PLAYER_METHODS)):
                raise SystemExit('Unexpected player test or repetition')
            if CACHED_SEARCH and (children or len(names) != 1 or not all(n.startswith('test') for n in names)):
                raise SystemExit('Unexpected cached search test or repetition')
            if STRICT_SELECTION:
                if children or len(names) != 1 or methods[suite] & names:
                    raise SystemExit('Unexpected focused test repetition or identifier')
                method, = names
                if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', method):
                    raise SystemExit('Expected a named, non-parameterized test')
                if target == 'HomeShareCaptures' and method not in FRAME_METHODS[suite]:
                    raise SystemExit('Unexpected focused UI test')
            methods[suite].update(names)
        if suite in SAVE_METHODS:
            label = ' '.join(node.get(key) or '' for key in ('name', 'nodeIdentifier', 'nodeIdentifierURL'))
            for method in SAVE_METHODS[suite]:
                if method.partition('(')[0] in label:
                    methods[suite].add(method)
            if kind == 'test case run' and suite == 'TelegramMusicDownloadTests' and not children:
                expanded.add(label)
        # Count parameterized runs once, at the leaves.
        outcome = (node.get('result') or '').lower()
        if COPY_PLAYLIST and target == 'HomeShareCaptures':
            print(f'{suite}/{method}: ' + ('passed' if outcome == 'passed' else 'failed or missing'))
        if CACHED_SEARCH and suite == 'CachedMusicSearchScreens' and not children:
            method, = names
            if method in SEARCH_METHODS:
                print('Search control: ' + method + (': passed' if outcome == 'passed' else ': failed or missing'))
        if outcome == 'passed':
            if not children:
                passed[suite] += 1
        elif outcome or not children:
            other[suite] += 1
        return 1

    summary = report('summary')
    cases = sum(visit(root) for root in report('tests')['testNodes'])
    for suite in suites:
        print(f'{suite}: {passed[suite]} passed, {other[suite]} not passed')
    if PLAYER_ONLY and (methods != {'LocalPlaylistScreens': set(PLAYER_METHODS)} or cases != 2
                        or summary['passedTests'] != 2 or summary['totalTestCount'] != 2):
        return False
    if STRICT_SELECTION:
        required = {suite: COPY_COUNTS[suite] if target == 'WharfTests' else len(FRAME_METHODS[suite])
                    for suite in suites}
        if passed != required or not (cases == summary['passedTests'] == summary['totalTestCount']
                                      == sum(required.values())):
            return False
    elif CACHED_SEARCH:
        suite, = suites
        required = 6 if target == 'WharfTests' else len(SEARCH_METHODS)
        if target == 'HomeShareCaptures' and methods[suite] != set(SEARCH_METHODS):
            return False
        if not (len(methods[suite]) == cases == passed[suite] == summary['passedTests']
                == summary['totalTestCount'] == required):
            return False
    elif MUSIC and not COLD:
        if CONTROL:
            return (cases == 2 and summary['failedTests'] == 2 and not summary['passedTests']
                    and not summary['skippedTests'] and not summary.get('expectedFailures', 0)
                    and not any(passed.values()) and all(n == 1 for n in other.values())
                    and methods == {'TelegramMusicCacheTests': {SAVE_METHODS['TelegramMusicCacheTests'][1]},
                                    'TelegramMusicDownloadTests': {SAVE_METHODS['TelegramMusicDownloadTests'][0]}})
        if SAVES and target == 'WharfTests':
            if methods != {suite: set(expected) for suite, expected in SAVE_METHODS.items()}:
                return False
            if passed['TelegramMusicCacheTests'] != len(SAVE_METHODS['TelegramMusicCacheTests']):
                return False
            # Xcode can group the nine post-write mutation cases under the same method.
            if (passed['TelegramMusicDownloadTests'], len(expanded)) not in ((3, 0), (11, 9)):
                return False
        elif ALLOWED and target == 'WharfTests':
            if passed != {'TelegramMusicCacheTests': 1, 'TelegramMusicDownloadTests': 1}:
                return False
        elif PLAY and target == 'WharfTests':
            if (passed != {'TelegramMusicCacheTests': 1} or methods != {
                    'TelegramMusicCacheTests': {SAVE_METHODS['TelegramMusicCacheTests'][0]}}):
                return False
        elif RETAINED and target == 'WharfTests':
            if passed != {'TelegramMusicCacheTests': 1}:
                return False
        elif target == 'WharfTests':
            if (passed['TelegramMusicOwnerTests'], passed['TelegramMusicDownloadTests']) not in ((9, 8), (17, 17)):
                return False
            if passed != {**passed, 'PlayerSectionTests': 6, 'TelegramMusicCacheTests': 9, 'CachedMusicReleaseUITests': 3}:
                return False
        elif passed != {'LocalPlaylistScreens': 3}:
            return False
    elif COLD or TOPIC == 'Playlist':
        required = ({'PlayerSectionTests': 6} if target == 'WharfTests'
                    else {'LocalPlaylistScreens': 2})
        if COLD:
            # Some Xcode versions group Swift Testing arguments under their method.
            if target == 'WharfTests':
                if (passed['TelegramMusicOwnerTests'], passed['TelegramMusicDownloadTests']) not in ((9, 8), (17, 17)):
                    return False
                required = {**passed, 'TelegramMusicCacheTests': 9, 'CachedMusicReleaseUITests': 3}
            else:
                required = {'OfflineMusicScreens': 1}
        if passed != required:
            return False
    return (all(passed.values()) and not any(other.values()) and summary['passedTests'] >= cases
            and not summary['failedTests'] and not summary['skippedTests'] and not summary.get('expectedFailures', 0))


def player_frames(size):
    # Compact Cover at XXXL visits the reader first. Bind each frame to its test.
    prefix = 'Player' if size == 'L' else 'Player-XXXL'
    words = ('Words-Cover', 'Words-Lyrics') if size == 'L' else ('Words-Lyrics', 'Words-Cover')
    stages = ('Opening-Lyrics', 'Opening-Queue', 'Opening-Cover', 'Playing-Cover', *words,
              'Next-Opening', 'Next-Playing', 'Next-Words', 'Buffered-Words', 'Resumed-Words')
    return {f'{prefix}-{i:02d}-{stage}' for i, stage in enumerate(stages, 1)}


def screens(result, suites):
    source = TEMP / ('ColdAttachments' if COLD else 'FocusedAttachments')
    if FRAME_METHODS and (source.exists() or source.is_symlink()):
        raise SystemExit('Expected a fresh attachment export')
    export = subprocess.run(['xcrun', 'xcresulttool', 'export', 'attachments', '--path', result,
                             '--output-path', source], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    manifest = source / 'manifest.json'
    if source.is_symlink() or manifest.is_symlink() or not manifest.is_file():
        print('No attachment manifest')
        return False
    output = TEMP / 'WharfExamples'
    strict_frames = PLAYER_ONLY or bool(FRAME_METHODS)
    output.mkdir(exist_ok=not strict_frames)
    frame_files = set()
    valid_frames = True
    labels = set()
    seen = set()
    count = 0
    for test in json.loads(manifest.read_text()):
        parts = test['testIdentifier'].split('/')
        if len(parts) < 2:
            continue
        suite = parts[-2].removeprefix('HomeShareCaptures.')
        if suite not in suites:
            continue
        if FRAME_METHODS:
            allowed_frames = FRAME_METHODS[suite].get(unquote(parts[-1]).removesuffix('()'))
            if not allowed_frames:
                continue
        elif PLAYER_ONLY:
            size = PLAYER_METHODS.get(unquote(parts[-1]).removesuffix('()'))
            if not size:
                continue
            allowed_frames = player_frames(size)
        for item in test['attachments']:
            # No raw tree, paths, IDs, text, screenshot contents or arbitrary
            # attachments. Only known control categories and counts.
            if (PLAYER_ONLY or MUSIC) and not COLD and suite == 'LocalPlaylistScreens':
                status = re.fullmatch(r'CueCheck-(L|XXXL)-(0[1-9]|10|11)-(mini|title|caption|earlier|later|spinner|container|other|clock|echo|mirror|mixed|words|all)-([0-9]{1,2})(?:_\d+_[A-Fa-f0-9-]+)?(?:\.txt)?',
                                      item.get('suggestedHumanReadableName') or '')
                if status and (status[1] == size if PLAYER_ONLY else status[2] <= '09'):
                    print('Player status: ' + ' '.join(status.groups()))
            if COLD:
                checkpoint = re.fullmatch(r'Proof7324-([A-Za-z]{2,24})(?:_\d+_[A-Fa-f0-9-]+)?(?:\.txt)?',
                                          item.get('suggestedHumanReadableName') or '')
                if checkpoint and checkpoint[1] in (
                        'online offline idle connection chat menu preAction cache committed music cached play start seek '
                        'advancing downloadTo destination preDownload publish installed verified back clear cleared empty '
                        'local done noWindow timeout seedFailed sourceFailed external denied provider fileRPC '
                        'publicationFailed unreadable unavailable notHittable').split():
                    print('Offline checkpoint: ' + checkpoint[1])
            name = item.get('suggestedHumanReadableName') or ''
            match = re.fullmatch(r'WharfExample-([A-Za-z0-9][A-Za-z0-9_-]{0,79}?)(?:_\d+_[A-Fa-f0-9-]+)?\.(png|jpe?g)',
                                 name)
            filename = item.get('exportedFileName') or ''
            if not match or not filename or Path(filename).name != filename:
                if FRAME_METHODS and name.startswith('WharfExample-'):
                    valid_frames = False
                continue
            image = source / filename
            if image.is_symlink() or not image.is_file():
                if FRAME_METHODS:
                    valid_frames = False
                continue
            label, ext = match.groups()
            if STRICT_SELECTION and (ext != 'png' or image.stat().st_nlink != 1):
                valid_frames = False
                continue
            if strict_frames:
                file_id = image.stat().st_ino if FRAME_METHODS else filename
                if label not in allowed_frames or label in labels or file_id in frame_files:
                    valid_frames = False
                    continue
                frame_files.add(file_id)
            if COLD and label not in {'Offline-' + key for key in ('01-Telegram-actions', '03-Cached-Music',
                        '04-Download-action', '05-Download-To', '08-Empty-cache', '09-On-My-iPhone',
                        'cache-advancing', 'document-advancing')}:
                continue
            signature = b'\x89PNG\r\n\x1a\n' if ext == 'png' else b'\xff\xd8\xff'
            with image.open('rb') as stream:
                if not stream.read(8).startswith(signature):
                    if FRAME_METHODS:
                        valid_frames = False
                    continue
                # A partial walkthrough is useful, but not a truncated PNG.
                if STRICT_SELECTION and (stream.read(8) != b'\0\0\0\rIHDR' or stream.seek(-12, os.SEEK_END) < 33
                                      or stream.read() != b'\0\0\0\0IEND\xae\x42\x60\x82'):
                    valid_frames = False
                    continue
            count += 1
            shutil.copyfile(image, output / f'WharfExample-{count:02d}-{label}.{ext}')
            labels.add(label)
            seen.add(suite)
    print(f'Validated example screens: {count}')
    # Only known fictional screens from the correct method may be inspected.
    # A later assertion can fail without discarding an earlier valid capture;
    # a partial set never passes the check.
    if FRAME_METHODS and (export.returncode or not valid_frames):
        return False
    if count:
        with open(os.environ['GITHUB_OUTPUT'], 'a') as outputs:
            print('screens=true', file=outputs)
    if STRICT_SELECTION:
        required = [frames for suite in suites for frames in FRAME_METHODS[suite].values()]
        if labels != set().union(*required) or len(labels) != sum(map(len, required)):
            print(f'Expected {sum(map(len, required))} distinct fixture screens from their designated tests')
            return False
    if CACHED_SEARCH and labels != set.union(*SEARCH_METHODS.values()):
        print(f'Expected all {len(set.union(*SEARCH_METHODS.values()))} distinct cached search screens from their designated tests')
        return False
    if PLAYER_ONLY and (not valid_frames or count != 22 or labels != player_frames('L') | player_frames('XXXL')):
        return False
    if MUSIC and not COLD:
        for prefix in ('Player-', 'Player-XXXL-'):
            if not all(any(label.startswith(f'{prefix}{i:02d}-') for label in labels) for i in range(1, 10)):
                return False
        if not {'10-Delete-Only-Playlist', '11-Queue-After-Deletion', '12-Second-Paused-After-Deletion',
                '13-Second-Replayed'} <= labels:
            return False
    return export.returncode == 0 and seen == set(suites) and (not COLD or count == len(labels) == 8)


def save_steps(device, output):
    # Render only fixed labels. Simulator output, errors and paths stay private.
    folder = None
    root = subprocess.run(['xcrun', 'simctl', 'get_app_container', device, 'ad.neko.wharf', 'data'], capture_output=True)
    if root.returncode == 0:
        data = Path(root.stdout.decode().strip())
        if data.is_absolute() and device.upper() in data.as_posix().upper().split('/'):
            folder = data / 'Library/Caches'
    checkpoints = {}
    for mode in ('cache', 'download'):
        seen = []
        for step in ('admission', 'permission', 'written', 'inspectStart', 'loaded', 'tracks', 'tags', 'inspected',
                     'decodeStart', 'opened', 'buffer', 'readFailedEarly', 'readFailedNearEnd', 'readFailedAtLength',
                     'readFailedAfterLength', 'endOfFile', 'length', 'decoded', 'digest', 'rechecked',
                     'identity', 'published'):
            name = 'SaveStage-' + mode + '-' + step
            if (folder and (folder / name).is_file()) or name.encode() in output.splitlines():
                seen.append(step)
        print('Save checkpoints: ' + mode + ': ' + (', '.join(seen) or 'none'))
        checkpoints[mode] = set(seen)
    return checkpoints


def simulator(lane):
    suites = SUITES[TOPIC][lane]
    if not suites:
        raise SystemExit('Missing test selection')
    scheme, target = ('Wharf', 'WharfTests') if lane == 'app' else ('HomeShareCaptures', 'HomeShareCaptures')
    types = json.loads(subprocess.check_output(['xcrun', 'simctl', 'list', 'devicetypes', '-j'],
                                               stderr=subprocess.DEVNULL))['devicetypes']
    ios26 = TOPIC == 'Playlist' and os.getenv('DEVELOPER_DIR') == '/Applications/Xcode_26.6.app/Contents/Developer'
    name, runtime = ('iPhone 17 Pro', '26-5') if ios26 else ('iPhone 18 Pro', '27-2')
    model = next(item['identifier'] for item in types if item['name'] == name)
    if LYRICS_DOWNLOAD:
        if (lane, name, runtime) != ('ui', 'iPhone 18 Pro', '27-2'):
            raise SystemExit('Expected one dedicated iPhone')
        early_cancel = []
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, lambda *_: early_cancel.append(True))
    device = subprocess.check_output(['xcrun', 'simctl', 'create', 'WharfExamples', model,
                                      f'com.apple.CoreSimulator.SimRuntime.iOS-{runtime}'],
                                     text=True, stderr=subprocess.DEVNULL).strip()
    try:
        options = ['-project', 'Wharf.xcodeproj', '-scheme', scheme, '-jobs', '3',
                   '-destination', f'platform=iOS Simulator,id={device}', '-derivedDataPath', TEMP / 'WharfDD',
                   '-onlyUsePackageVersionsFromResolvedFile']
        if LYRICS_OFFLINE or LYRICS_DOWNLOAD:
            def interrupted(*_):
                raise SystemExit('Lyrics check interrupted')
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, interrupted)
            options.extend(['-configuration', 'Debug'])
            if LYRICS_DOWNLOAD:
                if early_cancel:
                    interrupted()
                options.append('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG WHARF_LYRICS_DOWNLOAD_QA')
        build('xcodebuild', 'build-for-testing', '-quiet', *options)
        if lane == 'ui':
            subprocess.run(['xcrun', 'simctl', 'bootstatus', device, '-b'], check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        result = TEMP / ('Control.xcresult' if CONTROL else 'Cold.xcresult' if COLD else f'Focused-{lane}.xcresult')
        cases = {'LocalEmbeddedCoverTests': '/telegramPlaybackRecoversOnlyCompleteAlreadyReadPictures()',
                 'TelegramAdapterTests': '/listingAudioProjectionDoesNotRenameOrReaddressTheFile()'}
        if ALLOWED:
            cases['TelegramMusicCacheTests'] = '/exactExportVerifiedReadbackAndDuplicateAcrossProjections()'
            cases['TelegramMusicDownloadTests'] = '/exactSelectionThroughKeepBothQueueAndColdLocalReadback()'
        if RETAINED:
            cases['TelegramMusicCacheTests'] = '/newlyRestrictedReadRetiresPreviousRendition()'
        if PLAY:
            cases['TelegramMusicCacheTests'] = '/' + SAVE_METHODS['TelegramMusicCacheTests'][0]
        selected = [f'-only-testing:{target}/{suite}' + cases.get(suite, '') for suite in suites]
        if SAVES and lane == 'app':
            selected = [f'-only-testing:{target}/{suite}/{method}' for suite, methods in SAVE_METHODS.items()
                        for method in methods]
        if FRAME_METHODS and lane == 'ui':
            selected = [f'-only-testing:{target}/{suite}/{method}' for suite in suites for method in FRAME_METHODS[suite]]
        elif COLD and lane == 'ui':
            selected = [f'-only-testing:{target}/OfflineMusicScreens/testColdCopies']
        elif lane == 'ui' and (MUSIC or TOPIC == 'Playlist'):
            selected = [f'-only-testing:{target}/LocalPlaylistScreens/{method}' for method in PLAYER_METHODS]
            if MUSIC:
                selected.append(f'-only-testing:{target}/LocalPlaylistScreens/testDeletePausedPlaylist')
        tests = subprocess.run(['xcodebuild', 'test-without-building', *options, '-disableAutomaticPackageResolution',
                                '-skipPackageUpdates', '-parallel-testing-enabled', 'NO', '-collect-test-diagnostics',
                                'never', '-resultBundlePath', result, *selected],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if ALLOWED and lane == 'app':
            stages = save_steps(device, tests.stdout)
            if CONTROL:
                print('Previous reader only; not a candidate test result')
                # A red control is useful only when both selected operations actually crossed
                # authorization, completed the file and failed at the end of the old read loop.
                if not verify(result, suites, target) or not tests.returncode or not all(
                        {'permission', 'written', 'inspected', 'buffer'} <= path and
                        {'readFailedAtLength', 'readFailedAfterLength'} & path and
                        'published' not in path for path in stages.values()):
                    raise SystemExit('Prior end-of-file failure not established')
                print('Previous reader reproduced both final read errors')
                return
        # Export first, even after a failed test or if the result tree cannot be verified.
        complete = lane != 'ui' or LYRICS_DOWNLOAD or screens(result, suites)
        if tests.returncode:
            failure_locations(tests.stdout, {suite + '.swift' for suite in suites})
        if not verify(result, suites, target) or tests.returncode or not complete:
            raise SystemExit('Selected tests or example screens failed or incomplete')
        if PLAY and lane == 'app':
            print('Ordinary play passed: original item advancing, two playlist entries, no cache transfer', flush=True)
    finally:
        if LYRICS_OFFLINE or LYRICS_DOWNLOAD:
            # Keep both cleanup attempts even on build/test failure or cancellation.
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            try:
                subprocess.run(['xcrun', 'simctl', 'shutdown', device], timeout=10,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            finally:
                subprocess.run(['xcrun', 'simctl', 'delete', device], timeout=15, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            for action in ('shutdown', 'delete'):
                subprocess.run(['xcrun', 'simctl', action, device], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def overlay(name, reverse=False):
    subprocess.run(['git', 'apply', '--index', *(['--reverse'] if reverse else []),
                    f'.github/scripts/{name}.patch'], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


try:
    lane = sys.argv[1]
    if COMBINED and PLAY:
        # One hosted Mac, one real player test, a separate upgrade installation,
        # then the isolated UI checks. Never substitute the broader save suite.
        if lane not in ('app', 'ui') or '[upgrade]' not in MESSAGE or any(
                flag in MESSAGE for flag in ('[saves]', '[allowed]', '[compare]', '[cancel]', '[cold]', '[retained]')):
            raise SystemExit('Unexpected test selection')
        subprocess.run(['git', 'diff', '--quiet', 'HEAD', '--'], check=True)
        print('Independent simulator: ' + ('Play then upgrade' if lane == 'app' else 'player and deletion'), flush=True)
    if TOPIC == 'LyricsDownload' or MESSAGE.lower().startswith(DOWNLOAD_PREFIX.lower()):
        if (not LYRICS_DOWNLOAD or sys.argv[1:] != ['ui'] or os.getenv('GITHUB_EVENT_NAME') != 'push'
                or os.getenv('GITHUB_REPOSITORY') != 'iebb/wharf' or os.getenv('GITHUB_RUN_ATTEMPT') != '1'
                or os.getenv('GITHUB_REF') != 'refs/heads/ci/wharf-public-6463'
                or json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_bytes())['repository']['private'] is not False):
            raise SystemExit('Expected only the initial download iPhone check')
        import runpy
        from tempfile import TemporaryDirectory
        speech = runpy.run_path('.github/scripts/lyrics-speech.py')['speech']
        # Also discard the built app, test log and result bundle privately.
        with TemporaryDirectory(dir=TEMP) as private:
            TEMP = Path(private)
            with speech(TEMP):
                simulator('ui')
    elif TOPIC == 'Lyrics' or MESSAGE.lower().startswith(LYRICS_PREFIX.lower()):
        if (not LYRICS_OFFLINE or sys.argv[1:] != ['ui'] or os.getenv('GITHUB_EVENT_NAME') != 'push'
                or os.getenv('GITHUB_REPOSITORY') != 'iebb/wharf' or os.getenv('GITHUB_RUN_ATTEMPT') != '1'
                or os.getenv('GITHUB_REF') != 'refs/heads/ci/wharf-public-6463'
                or json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_bytes())['repository']['private'] is not False):
            raise SystemExit('Expected only the initial offline lyrics iPhone check')
        simulator('ui')
    elif TOPIC == 'Playlist' and MESSAGE.lower().startswith(COPY_PREFIX.lower()):
        if (not COPY_PLAYLIST or sys.argv[1:] not in (['app'], ['ui']) or f'[no-{lane}]' in flags
                or os.getenv('GITHUB_RUN_ATTEMPT') != '1' or os.getenv('GITHUB_REF') != 'refs/heads/ci/wharf-public-6463'):
            raise SystemExit('Expected the initial copy and playlist app or UI selection on the test branch')
        if (not all(COPY_COUNTS.get(suite) for suite in SUITES[TOPIC]['app'])
                or not all(COPY_METHODS.get(suite) for suite in SUITES[TOPIC]['ui'])):
            raise SystemExit('Missing copy or playlist allowlist')
        simulator(lane)
    elif TOPIC == 'Playlist' and MESSAGE.lower().startswith(SEARCH_PREFIX.lower()):
        # Keep this opt-in separate from overlays and the ordinary playlist selection.
        if (not CACHED_SEARCH or sys.argv[1:] not in (['app'], ['ui']) or os.getenv('GITHUB_RUN_ATTEMPT') != '1'
                or os.getenv('GITHUB_REF') != 'refs/heads/ci/wharf-public-6463'):
            raise SystemExit('Expected the initial cached search app or UI selection on the test branch')
        simulator(lane)
    elif TOPIC == 'Playlist' and MESSAGE.lower().startswith('playlist checks: [player-only]'):
        # One initial UI job only. Do not fall back to a broader selection on a malformed opt-in.
        if not PLAYER_ONLY or sys.argv[1:] != ['ui'] or os.getenv('GITHUB_RUN_ATTEMPT') != '1':
            raise SystemExit('Expected the initial player-only UI selection')
        subprocess.run(['git', 'diff', '--quiet', 'HEAD', '--'], check=True, stderr=subprocess.DEVNULL)
        overlay('player-waits')
        try:
            simulator('ui')
        finally:
            overlay('player-waits', reverse=True)
    elif CONTROL:
        overlay('previous-reader')
        try:
            original = subprocess.check_output(['git', 'rev-parse', ':Wharf/TelegramMusicCache.swift']).strip()
            if original != b'18b7a97703d7ddc36a92c728455c9aaff9cdc675':
                raise SystemExit('Unexpected control reader')
            overlay('save-stages')
            try:
                simulator('app')
            finally:
                overlay('save-stages', reverse=True)
        finally:
            overlay('previous-reader', reverse=True)
    elif lane == 'package' or (COMBINED and not SAVES and lane == 'app' and '[cancel]' in MESSAGE):
        # Reuse the combined runner's first step only for the outstanding
        # permission matrix. The retained-copy app and upgrade are separate.
        package()
    elif MUSIC and lane == 'ui':
        # Separate simulator installations and result bundles. The deliberately
        # delayed sample and the network-denied copy probe never run together.
        failed = False
        if '[cancel]' in MESSAGE and not COMBINED:
            try:
                package()
            except (SystemExit, Exception):
                print('Cancellation matrix incomplete')
                failed = True
        overlay('player-waits')
        try:
            simulator('ui')
        except (SystemExit, Exception):
            # The cold copy overlay does not include the delayed player helper.
            print('Player or playlist walkthrough incomplete')
            failed = True
        finally:
            overlay('player-waits', reverse=True)
        if '[cold]' in MESSAGE:
            if subprocess.run([sys.executable, '-I', '-B', __file__, 'cold']).returncode:
                failed = True
        if failed:
            raise SystemExit('At least one iPhone walkthrough is incomplete')
    else:
        if COLD and lane in ('cold', 'ui'):
            overlay('cold-copies')
            lane = 'ui'
        if lane not in ('app', 'ui'):
            raise SystemExit('Unknown lane')
        incomplete = False
        if SAVES and lane == 'app' and '[compare]' in MESSAGE:
            print('Previous reader: one permitted song through each option', flush=True)
            if subprocess.run([sys.executable, '-I', '-B', __file__, 'control']).returncode:
                print('Previous reader comparison incomplete')
                incomplete = True
            subprocess.run(['git', 'diff', '--quiet', 'HEAD', '--'], check=True)
            print('Candidate reader: fresh installation without probes', flush=True)
        tracing = ALLOWED and lane == 'app'
        if tracing:
            overlay('save-stages')
        try:
            simulator(lane)
        except SystemExit as error:
            if lane != 'app' or '[upgrade]' not in MESSAGE or str(error) == 'Compilation failed':
                raise
            print('App checks incomplete; continuing with isolated upgrade')
            incomplete = True
        finally:
            if tracing:
                overlay('save-stages', reverse=True)
        if (CACHE or MUSIC) and lane == 'app' and '[upgrade]' in MESSAGE:
            # Complete the recent public lineage from the literal public URL.
            # No private repository, persisted token or untrusted revision input.
            sha = os.environ['GITHUB_SHA']
            if not re.fullmatch('[a-f0-9]{40}', sha):
                raise SystemExit('Invalid public commit')
            # The depth includes HEAD. Leave room for test-only changes without
            # switching to full history. The upgrade preflight still pins the old
            # commit and rejects missing or merged ancestry before either build.
            subprocess.run(['git', 'fetch', '--quiet', '--no-tags', '--no-recurse-submodules', '--depth=24',
                            'https://github.com/iebb/wharf.git', sha], check=True,
                           env={**os.environ, 'GIT_TERMINAL_PROMPT': '0'},
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if subprocess.run([sys.executable, '-I', '-B', '.github/scripts/cache-upgrade.py'],
                              stderr=subprocess.DEVNULL).returncode:
                raise SystemExit('In-place cache upgrade incomplete')
        if incomplete:
            raise SystemExit('Selected app checks failed or incomplete')
except Exception:
    raise SystemExit('Unable to verify focused checks')
