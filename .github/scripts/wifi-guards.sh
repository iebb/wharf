#!/bin/bash
# One ordinary Wharf test host, separate from both replay devices.
set -euo pipefail
umask 077
ulimit -c 0

# Build filters only: preserve the incoming pipe on fd 3 while Python reads this script.
if [[ ${1:-} == compile || ${1:-} == races || ${1:-} == buffered ]]; then
  exec python3 -I -B - "$1" 3<&0 <<'PY'
import json, os, re, subprocess, sys
from pathlib import Path

# Only tracked public source basenames (plus the pinned generated Go companion).
try:
    paths = subprocess.check_output(['git', '-C', os.environ['GITHUB_WORKSPACE'], 'ls-files', '-z',
                                     '--', '*.go', '*.swift', '*.h'], stderr=subprocess.DEVNULL)
except (OSError, subprocess.CalledProcessError):
    raise SystemExit('Unable to verify public source names')
sources = {os.path.basename(p) for p in paths.decode(errors='replace').split('\0')}
sources.add('wharf_music_open.go')
location = re.compile(r'(?:[^:]*/)?([A-Za-z0-9_+-]+\.(?:swift|go|h))(:[0-9]{1,7}(?::[0-9]{1,7})?): (.*)')
# Emit fixed diagnostic phrases, never the original message, symbols or source excerpts.
phrases = (
    'main actor-isolated', 'actor-isolated', 'non-sendable', 'sendable', 'not marked with',
    'cannot convert', 'cannot infer', 'cannot assign', 'cannot find', 'has no member', 'does not conform',
    'ambiguous', 'missing argument', 'extra argument', 'incorrect argument', 'missing return', 'type-check',
    'inaccessible', 'unavailable', 'deprecated', 'never used', 'never mutated', 'unused', 'async',
    'undefined', 'redeclared', 'redeclaration', 'unknown field', 'cannot use', 'not enough arguments',
    'too many arguments', 'mismatched types', 'syntax error', 'not used', 'no such module', 'no such file',
    'could not resolve package dependencies', 'failed to build module', 'emit-module command failed',
    'compiler command failed', 'linker command failed', 'build failed', 'expected',
)
seen = set()
# Build-for-testing never starts a test or provisions a fixture. Keep even
# generated macro diagnostics to public file names and compiler vocabulary.
# No quoted values, source excerpts, paths, environment, or free-form messages.
keywords = set('''a an after already also ambiguous argument arguments arm64 as assigned assignment async at attached attribute
available before between binding block build built by call called calling can cannot captured captures capture cast change class
closure code command compiler compiling conformance conform conformance constant context converting could crash data declaration
declared default different does duplicate during dynamic emit emitting empty enabled enum error escaping expansion expected explicit
expression failed failure fatal file find first for from function generic group has have header import in incorrect init initializer
input instance instead integer interface internal into invalid is isolated isolation issue it its job label ld library line linker
load macro main member mismatched missing module must name named needs never no nonescaping nonisolated not object of on only
operation operator optional or original output overload parameter passing path plugin possible preceding process produce produced
property protocol provide reference references referencing requires resource result return returning rule run same scope self send
sendable sending should signal simulator source static string struct subscript success swift swiftc symbol symbols synthesizing task
test tests that the this to tool try tuple type unavailable unable undefined unexpected unknown unresolved use used user valid
value variable warning was while with without write xcodebuild xcresulttool actor conflict risks race races causing may introduce
cannotconvert time typechecking invocation incomplete compatible incompatibility permission denied multiple commands produce
script execution exited exit fatal clang compiling phases metadata extraction application intent app intents shortcuts simulator
sdk deployment target platform disk space left timeout timed out verification parse parsing failed install installed project package
parameterized serialized expansion thrown throws throw throwing isolation concurrent concurrency unsupported support invalid redeclaration
linking compiled ambiguous references succeeds error macos underlying reason open pipe generating interrupted abort trap segmentation fault'''.split())
coordinates_rx = re.compile(r'([A-Za-z0-9_+-]+\.(?:swift|go|h))(:\d{1,7}(?::\d{1,7})?)?')

def diagnostic(line):
    line = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', line).strip()
    if re.search(r'\b(?:fatal )?error:|\bUndefined symbols\b|\*\* TEST BUILD FAILED \*\*|\bfailed with a nonzero exit code', line):
        labels = [name + pos for name, pos in coordinates_rx.findall(line) if name in sources][:3]
        words = [word for word in re.findall(r'[a-z]+', line.lower()) if word in keywords][:30]
        generated = 'generated test assertion' if 'macro expansion' in line or '__swiftmacro' in line else ''
        msg = ' '.join(['Build issue:', *labels, generated, *words]).strip()
        if msg not in seen and len(seen) < 100:
            seen.add(msg)
            print(msg, flush=True)
    prefix = ''
    source = location.fullmatch(line)
    if source:
        name, coordinates, line = source.groups()
        if name in sources:
            prefix = name + coordinates + ': '
    marker = re.match(r'(?:(?:xcodebuild|clang|ld|swiftc): )?(fatal error|error|warning): ', line)
    if marker:
        severity = marker[1]
    elif source and name.endswith('.go'):
        severity = 'error'  # Go omits the severity in source diagnostics.
    else:
        return
    text = line.lower()
    category = next((item for item in phrases if item in text), 'compiler diagnostic')
    message = f'{prefix}{severity}: {category}'
    if message not in seen:
        print(message, flush=True)
        seen.add(message)

buffered = sys.argv[1] == 'buffered'
races = sys.argv[1] == 'races' or buffered
required = set()
if buffered:
    # Require every checked-in streaming test, not just a minimum number of passes.
    for source in (Path(os.environ['GITHUB_WORKSPACE']) / 'Engine/core').glob('*_test.go'):
        required.update(re.findall(r'^func\s+(TestStreamMusic\w*)\s*\(', source.read_text(), re.M))
    body = 'TestStreamMusicRefillLargeBufferedBody'
    policy = 'TestStreamMusicRefillLargeBufferedTailPolicy'
    if not {body, policy} <= required:
        raise SystemExit('Missing the large buffered proof')
    # Go replaces spaces in subtest names with underscores.
    required.update(body + '/' + case for case in ('matching', 'near_start', 'inside_overlap',
                                                  'digest-only_interior', 'near_end'))
    required.update({policy + '/ETag', policy + '/Cache-Control'})
passed = failed = 0
for line in os.fdopen(3, errors='replace'):
    if not races:
        diagnostic(line)
        continue
    # Go 1.26 separates build output from the tests' own stdout/stderr.
    try:
        event = json.loads(line)
    except json.JSONDecodeError:
        diagnostic(line)  # toolchain stderr, still subject to the same allowlist
        continue
    if not isinstance(event, dict):
        continue
    action = event.get('Action')
    name = event.get('Test', '')
    if buffered and action == 'run':
        required.add(name)  # Include every started subtest.
    elif buffered and action == 'pass':
        required.discard(name)
    if action == 'build-output':
        diagnostic(event['Output'])
    elif action == 'build-fail':
        print('error: Go build failed')
        if buffered:
            failed += 1
    elif action in ('pass', 'fail', 'skip') and re.fullmatch(r'TestStreamMusic[A-Za-z0-9_]*', name):
        print(f'{name}: {action}')
        if action == 'pass':
            passed += 1
        else:
            failed += 1
    elif buffered and action in ('skip', 'fail'):
        failed += 1  # Includes subtests and package-level failures.
if required:
    raise SystemExit(f'Missing {len(required)} required streaming test passes')
if races and (not passed or failed):
    raise SystemExit(1)
PY
fi

suites=(
  PlayedMusicCaptureTests OfflinePlaybackStoreTests
  CachedMusicPresentationTests CachedMusicConfirmationTests
  MusicWiFiTransferTests MusicRefillGuardTests
)
selected=()
if [[ ${1:-} == handoff ]]; then
  # Select whole suites so added handoff cases and all argument runs are included.
  suites=(MusicWiFiTransferTests MusicRefillGuardTests OfflinePlaybackStoreTests)
elif [[ ${1:-} == retry ]]; then
  suites=(MusicRetryTests)
  trap 'exit 1' INT TERM
fi
for suite in "${suites[@]}"; do selected+=("-only-testing:WharfTests/$suite"); done

lab=$(mktemp -d "$RUNNER_TEMP/WharfWiFi.XXXXXX")
device=''
cleanup() {
  if [[ -n "$device" ]]; then
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device" >/dev/null 2>&1 || true
  fi
  rm -rf "$lab"
}
trap cleanup EXIT
device=$(xcrun simctl create Wharf-WiFi-Guards com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro \
  com.apple.CoreSimulator.SimRuntime.iOS-27-2 2>/dev/null)
result="$lab/guards.xcresult"
status=0
# Never forward app output or diagnostics. Recover counts even on test failure.
xcodebuild test-without-building -project Wharf.xcodeproj -scheme Wharf \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
  -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution -skipPackageUpdates \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 120 \
  -resultBundlePath "$result" "${selected[@]}" >/dev/null 2>&1 || status=$?

python3 -I -B - "$result" "$device" "${suites[@]}" <<'PY'
import json, re, stat, subprocess, sys
from pathlib import Path
from urllib.parse import unquote

# Only the two local fixtures write these files. Reject duplicate keys and never
# forward a path, exception, test title or unvalidated field to the public log.
def unique_object(pairs):
    data = dict(pairs)
    if len(data) != len(pairs):
        raise ValueError
    return data

def retry_fields(path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError
    with path.open('rb') as source:
        raw = source.read(4097)
    if len(raw) > 4096:
        raise ValueError
    data = json.loads(raw.decode('utf-8'), object_pairs_hook=unique_object)
    choices = {
        'stage': ('fixture', 'start', 'initial', 'pause', 'failed', 'reload', 'ready',
                  'identity', 'intent', 'position', 'advance', 'finished'),
        'phase': ('empty', 'loading', 'ready', 'failed', 'idle', 'other'),
        'state': ('playing', 'waiting', 'paused', 'other'),
    }
    times = ('beforeMS', 'afterMS', 'finalMS', 'targetMS')
    flags = ('changed', 'sameFile')
    fields = (*choices, *times, *flags, 'line')
    if (not isinstance(data, dict) or data.keys() != set(fields) or
            any(data[k] not in values for k, values in choices.items()) or
            any(type(data[k]) is not int or not -1 <= data[k] <= 60000 for k in times) or
            any(type(data[k]) is not bool for k in flags) or
            type(data['line']) is not int or not 0 <= data['line'] <= 1000):
        raise ValueError
    return ' '.join(f'{k}={str(data[k]).lower()}' for k in fields)

def retry_diagnostics(device):
    try:
        home = Path(subprocess.check_output(['xcrun', 'simctl', 'get_app_container', device, 'ad.neko.wharf', 'data'],
                                            text=True, stderr=subprocess.DEVNULL, timeout=30).strip())
        cache = home / 'Library/Caches'
        if not home.is_absolute() or cache.resolve() != home.resolve() / 'Library/Caches':
            raise ValueError
    except Exception:
        print('Retry diagnostics: app container unavailable')
        return False
    complete = True
    for label in ('playing', 'paused'):
        try:
            fields = retry_fields(cache / f'MusicRetry-{label}.json')
        except Exception:
            fields = 'diagnostic missing or invalid'
            complete = False
        print(f'Retry {label}: {fields}', flush=True)
    return complete

def results(kind):
    data = subprocess.check_output(['xcrun', 'xcresulttool', 'get', 'test-results', kind, '--path', sys.argv[1]],
                                   stderr=subprocess.DEVNULL)
    return json.loads(data)

passed = dict.fromkeys(sys.argv[3:], 0)
other = dict.fromkeys(passed, 0)
retry_only = sys.argv[3:] == ['MusicRetryTests']
retry_cases = ('retryWhilePlaying', 'retryWhilePaused')
retry_passes = set()
# Recover each case even if xcodebuild failed or produced no usable xcresult.
diagnostics_ok = not retry_only or retry_diagnostics(sys.argv[2])

def suite_ids(node, case=False):
    # Swift Testing display titles can differ from the actual suite. Match only
    # exact identifier components, excluding the case name and its arguments.
    matches = set()
    for field in ('nodeIdentifier', 'nodeIdentifierURL'):
        parts = (node.get(field) or '').split('/')
        for part in (parts[:-1] if case else parts):
            name = part.removeprefix('WharfTests.')
            if name in passed:
                matches.add(name)
    return matches

def visit(node, parents=frozenset()):
    kind = (node.get('nodeType') or '').lower()
    if kind == 'test suite':
        parents = suite_ids(node)
    case = kind in ('test case', 'test case run')
    if case:
        parents = parents | suite_ids(node, case=True)
        if len(parents) != 1:
            raise SystemExit('Unrecognized test suite')

    # Swift Testing can group argument runs under one case. Check every run,
    # count passes at the leaves only, and return one logical case per group.
    children = sum(visit(child, parents) for child in node.get('children') or [])
    if not case:
        return children
    suite, = parents
    outcome = (node.get('result') or '').lower()
    # Two separate, non-parameterized tests, never two runs of one case.
    if retry_only and children:
        raise SystemExit('Unexpected retry test runs')
    if outcome == 'passed':
        if retry_only:
            methods = set()
            for field in ('nodeIdentifier', 'nodeIdentifierURL'):
                if node.get(field):
                    parts = unquote(node[field]).split('/')
                    if len(parts) > 1 and parts[-2].removeprefix('WharfTests.') != suite:
                        raise SystemExit('Unexpected retry suite')
                    methods.add(parts[-1].removesuffix('()'))
            if len(methods) != 1 or not methods.issubset(retry_cases):
                raise SystemExit('Unexpected retry test identifier')
            retry_passes.update(methods)
        if not children:
            passed[suite] += 1
    elif outcome or not children:
        other[suite] += 1
        if retry_only:
            return 1  # Report both cases by their fixed names below.
        # Never print a display title, parameter value or issue text.
        method = (node.get('nodeIdentifier') or '').split('/')[-1].split('(')[0]
        source = Path('WharfTests', suite + '.swift')
        if (re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', method) and source.is_file() and
                re.search(r'\bfunc\s+' + method + r'\s*\(', source.read_text())):
            print(f'{suite}/{method}: not passed')
    return 1

try:
    summary = results('summary')
    cases = sum(visit(root) for root in results('tests')['testNodes'])
    for suite, count in passed.items():
        print(f'{suite}: {count} passed, {other[suite]} not passed')
    if retry_only:
        for method in retry_cases:
            print(f"MusicRetryTests/{method}: {'passed' if method in retry_passes else 'not passed'}")
        if (not diagnostics_ok or cases != 2 or retry_passes != set(retry_cases) or
                summary['passedTests'] != 2 or summary['totalTestCount'] != 2):
            raise SystemExit('Expected both retry passes and diagnostics, and no other app tests')
    # The summary may count cases or individual argument runs. Never use the
    # aggregate to stand in for a missing suite or to hide a skipped run.
    if (not all(passed.values()) or any(other.values()) or summary['passedTests'] < max(cases, len(passed)) or
            summary['failedTests'] != 0 or summary['skippedTests'] != 0 or summary.get('expectedFailures', 0) != 0):
        raise SystemExit('Required app tests missing, failed or skipped')
except Exception:
    raise SystemExit('Unable to verify simulator test results')
PY
exit "$status"
