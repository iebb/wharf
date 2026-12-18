"""Opt-in ordinary M4A evidence, after build-for-testing. No shared simulator or external origin."""
from dataclasses import dataclass
import importlib.util
import json
import math
from pathlib import Path
import re
import select
import signal
import ssl
import sys
import threading
import time

# -I omits the script directory. Load only our sibling, not a module from cwd.
spec = importlib.util.spec_from_file_location('replay', Path(__file__).resolve().with_name('replay.py'))
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)
LIVE = ('offEast', 'offWest', 'onEast', 'onWest', 'repeatEast')
LOCAL = ('offlineEast', 'offlineWest')
SELECTOR = 'WiFiReplayTests/play()'
WIRE = set(b'''enter setup built starting preparing unavailable ready sent headers body eof pathDenied
               notViable flushed cancel returned tls privacy options creating created noPath noMetadata
               protocolDenied reportError sendError readError decodeError writeError eofError success
               readyDenied startReturned waiting failed pathLost timedOut preflight denied deactivated
               dnsFailure posixFailure tlsFailure unknownFailure submitting stale invalidStage invalidGET invalidRoute'''.split())
NOTES = set(b'''reserved reserveBusy reserveMissed reserveFailed attached attachFailed interrupted claimed
                claimFailed cancelled stopped bridgeEnd released wireFailed stored noProof noVersion rejected
                duplicate inspectFailed digestFailed commitFailed storeFailed'''.split())
ELIGIBILITY = {code.decode() for code in NOTES} | set('''
    assetEnter assetExit claimAttempt receiveEnter receiveExit
    closed ineligible didPlay pending sample ready busy artwork passiveNoPlay passiveArtwork
    noPlay noProgress transport epoch disabled invalid gap rate stall drift jump
    reserveFence ownerFailed sizeChanged attachFence ownerRevoked pollInvalid pollFence ownerChanged
    currentClosed currentEpoch currentMissing currentCapture currentRevision currentTicket
    currentScope currentOwner currentProgress currentInvalid alreadyClaimed noOwner
    noAsset protectionLoad protected tracksLoad noAudio noSpec policyOrWorker newTicket
    noWindow dispatchDenied stageOpen grantLost publishFence passiveCommitFailed'''.split())
FAILURES = set(b'''environment policy storage credentials listing stream player clock counters commit
                   identity local pair operation'''.split())


def require(ok, reason):
    # Only our own fixed assertion names, never errors from the tools or fixture.
    if not ok:
        print('Wi-Fi replay assertion failed:', reason, flush=True)
    replay.require(ok, reason)


@dataclass
class Read:
    at: float
    path: str
    purpose: str
    status: int = 0
    expected: int = 0
    sent: int = 0
    offset: int = 0
    interrupted: float = 0
    matched: bool = False
    versioned: bool = False
    notified: bool = False


class MeasuredDAV(replay.DAV):
    def serve(self):
        origin = self.server
        conditional = 'If-Match' in self.headers
        media = self.command == 'GET' and self.path in origin.files
        purpose = 'extra' if conditional else 'media' if media else 'prop' if self.command == 'PROPFIND' else 'other'
        self.read = Read(time.time(), self.path, purpose)
        with origin.lock:
            origin.reads.append(self.read)
            if conditional:
                # Reject a retry before sending a second body, even across plays.
                allowed = self.path not in origin.claimed
                origin.claimed.add(self.path)
        if len(self.headers.get_all('Authorization', [])) != 1:
            origin.errors.append('auth')
            return self.respond(401)
        if conditional:
            self.read.matched = media and self.headers.get_all('If-Match') == [origin.tags[self.path]]
            if not (allowed and self.read.matched and self.request_version == 'HTTP/1.1' and
                    self.headers.get_all('Host') == [f'{replay.HOST}:{origin.server_port}'] and
                    [v.lower() for v in self.headers.get_all('Connection', [])] == ['close'] and 'Range' not in self.headers):
                origin.errors.append('conditional')
                return self.respond(412)
        # Reuse the normal password verification, PROPFIND, ETags and range handling.
        super().serve()

    do_GET = do_HEAD = do_PROPFIND = serve

    def send_error(self, code, *args, **kwargs):
        # An unexpected method must not disappear from the provider totals.
        self.server.errors.append('unexpected')
        self.server.reads.append(Read(time.time(), '', 'other', status=code))
        self.close_connection = True
        self.send_response_only(code)
        self.end_headers()

    def respond(self, status, data=b'', **headers):
        read = self.read
        read.status = status
        read.expected = 0 if self.command == 'HEAD' else len(data)
        if status == 206:
            read.offset = int(headers['Content_Range'].split()[1].split('-')[0])
        if status in (200, 206):
            read.versioned = headers['ETag'] == self.server.tags[self.path]
            if not read.versioned:
                self.server.errors.append('version')
        super().respond(status, data, **headers)
        if read.purpose == 'extra' and status == 200:
            # Network.framework checks TLS EOF, not just Content-Length. Send
            # close_notify after the last byte; never fall back to a raw FIN.
            self.wfile.flush()
            self.connection.setblocking(False)
            try:
                self.connection.unwrap().close()
            except ssl.SSLWantReadError:
                # OpenSSL sent our alert and now wants the reciprocal one.
                # After verifying EOF the app may cancel instead of replying.
                self.connection.settimeout(2)
                try:
                    self.connection.unwrap().close()
                except (ssl.SSLEOFError, ConnectionResetError, TimeoutError):
                    pass
            read.notified = True

    def write_payload(self, data):
        read = self.read
        # Give AVFoundation time to switch ranges after parsing the M4A header.
        # Never shorten a response, fake a body error or initiate another read.
        pace = read.purpose == 'media' and read.status == 206 and read.offset < 4096 and len(data) > 65536
        while read.sent < len(data):
            chunk = data[read.sent:read.sent + (32768 if read.sent == 0 else 8192)]
            try:
                if pace and read.sent:
                    wait = .2 if read.sent == 32768 else .025
                    if select.select([self.connection], [], [], wait)[0]:
                        if self.connection.recv(1):
                            raise RuntimeError('Unexpected request body')
                        read.interrupted = time.time()  # peer closed while still owed payload
                        return
                read.sent += self.wfile.write(chunk)
            except (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError):
                if read.purpose != 'media' or read.status != 206:
                    raise
                read.interrupted = time.time()
                return


def diagnostics(output, starts):
    replay.report_checkpoint(output)
    # Recover observation windows even if a later assertion prevents the JSON
    # report. The successful proof uses the report, not these log timestamps.
    opened, closed = {}, {}
    for name, msec in re.findall(rb'\bWHARF_WIFI_START ([A-Za-z]{1,16}) (\d{13})\b', output)[:8]:
        label = name.decode()
        if label in LIVE + LOCAL:
            opened[label] = int(msec)
            if label in LIVE:
                starts[label] = int(msec) / 1000

    def relative(label, stamp):
        elapsed = stamp - opened.get(label, 0)
        return f'+{elapsed}ms' if label in opened and 0 <= elapsed <= 240000 else 'untimed'

    row_pattern = rb'\bWHARF_WIFI_OBS ([A-Za-z]{1,16}) (-?\d{1,6})' + rb' (\d{1,12})' * 7 + rb' (\d{1,13})' * 3 + rb'\b'
    for row in re.findall(row_pattern, output)[:8]:
        label = row[0].decode()
        if label not in LIVE + LOCAL:
            continue
        progress, gap, requests, ranged, payload, copies, duration, end, playing, until, stop = map(int, row[1:])
        closed[label] = stop
        window = ''
        if label in LIVE:
            region = f'{relative(label, playing)}..{relative(label, until)}' if playing and until else 'not observed'
            window = f' sampledPlaying={region}'
        print(f'{label}: observed advanceMs={progress} endMs={end} durationMs={duration or "unconfirmed"} '
              f'maxGapMs={gap} requests={requests} ranged={ranged} bytes={payload} copies={copies}{window}', flush=True)

    # A note belongs to its original capture even after close. Wire markers
    # have no owner: use only the containing wall-clock interval, not log order.
    pattern = rb'\bWHARF_WIFI_(WIRE|NOTE|ASSERT) (?:([A-Za-z]{1,16}) )?([A-Za-z]{1,32})(?: (\d{13}))?[ \t]*\r?$'
    timeline = []
    for kind, name, code, millis in re.findall(pattern, output, re.M):
        label, stamp = name.decode(), int(millis or 0)
        if kind == b'WIRE' and not name and code in WIRE:
            label = max((key for key in LIVE if key in opened and opened[key] <= stamp),
                        key=opened.get, default='unassigned')
            if stamp > closed.get(label, stamp):
                label = 'unassigned'
            event = 'wire'
        elif label in LIVE + LOCAL and kind == b'NOTE' and code in NOTES:
            event = 'note'
        elif label in LIVE + LOCAL and kind == b'ASSERT' and code in FAILURES:
            event = 'test assertion failed'
        else:
            continue
        timeline.append((stamp, f'{label} {relative(label, stamp)} {event}: {code.decode()}'))
    for _, line in sorted(timeline, key=lambda entry: entry[0])[:256]:
        print(line, flush=True)
    for code in re.findall(rb'\bWHARF_WIFI_FAILURE ([A-Za-z]{1,20})\b', output)[:2]:
        if code in FAILURES:
            print('Native test failed:', code.decode(), flush=True)


def eligibility(env, starts):
    # xcodebuild can drop stdout, especially on failure. Read the separate
    # per-play diagnostics even if the native pair was never published. Never
    # substitute them for the success report, origin accounting or wire proof.
    home = Path(replay.command(*replay.SIM, 'get_app_container', env['DEVICE'], 'ad.neko.wharf', 'data'))
    path = home / 'Library' / 'Caches' / f"Replay-{env['RUN']}-eligibility.json"
    with path.open('rb') as source:
        data = source.read(32769)
    report = json.loads(data) if len(data) <= 32768 else None
    if type(report) is not dict or type(report.get('songs')) is not dict or type(report.get('assertions')) is not dict:
        raise ValueError
    for label in LIVE:
        row = report['songs'].get(label)
        if type(row) is not dict or type(row.get('events')) is not dict:
            continue
        events = {}
        for code, item in row['events'].items():
            if code not in ELIGIBILITY or type(item) is not dict:
                continue
            n, ms, order, losses = (item.get(k) for k in ('count', 'firstMS', 'order', 'losses'))
            if (all(type(v) is int for v in (n, ms, order, losses)) and 1 <= n <= 4096 and
                    0 <= ms <= 240000 and 0 <= order < len(ELIGIBILITY) and 0 <= losses <= n):
                events[code] = (n, ms, order, losses)
        start, wall, media = row.get('startMS'), row.get('wallMS'), row.get('mediaMS')
        if type(start) is int and 10**12 <= start < 10**13:
            starts.setdefault(label, start / 1000)
        if not all(type(v) is int and 0 <= v <= 240000 for v in (wall, media)):
            continue

        def reason(key):
            value = row.get(key)
            return value if type(value) is str and value in events else 'none'

        def count(code):
            return events[code][0] if code in events else 0

        assertion = report['assertions'].get(label)
        failure = assertion if type(assertion) is str and assertion.encode() in FAILURES else 'none'
        ordered = sorted(events.items(), key=lambda pair: pair[1][2])
        lost = ' '.join(f'{code}={losses}' for code, (_, _, _, losses) in ordered if losses)
        print(f"{label}: eligibility samples={count('sample')} longestWallMs={wall} mediaMs={media} "
              f"ready={count('ready')} busyWait={count('busy')} artworkWait={count('artwork')} "
              f"assertion={failure} firstMiss={reason('firstMiss')} firstLoss={reason('firstLoss')} "
              f"lostWindows: {lost or 'none'}", flush=True)
        marks = ' '.join(f'{code}={n}@+{ms}' for code, (n, ms, _, _) in ordered)
        print(f'{label}: eligibility count@firstMs {marks or "none"}', flush=True)


def launch(root, env, phase, starts):
    # replay.command checkpoints failures and timeouts only. Inspect captured
    # test stdout on success too, before summary or report validation can fail.
    command = replay.command

    def checkpoint(output):
        diagnostics(output, starts)

    def observed(*args, **kwargs):
        output = command(*args, **kwargs)
        if args[:2] == ('xcodebuild', 'test-without-building'):
            checkpoint(output.encode())
        return output

    replay.command = observed
    try:
        return replay.launch_test(root, env, phase, SELECTOR, checkpoint=checkpoint)
    finally:
        replay.command = command
        if phase == 'capture':
            try:
                eligibility(env, starts)
            except Exception:
                # Diagnostics cannot change the result or expose a tool error.
                print('Wi-Fi eligibility evidence unavailable', flush=True)


def play(root, env, phase, starts=None):
    if starts is None:
        starts = {}
    report = launch(root, env, phase, starts)
    labels = LIVE if phase == 'capture' else LOCAL
    songs = report['songs']
    require(report['phase'] == phase and set(songs) == set(labels) and type(report['pid']) is int and report['pid'] > 0,
            'Incomplete playback evidence')
    for label in labels:
        s = songs[label]
        seconds = 12 if label.endswith('East') else 17
        require(all(type(s[k]) in (int, float) and math.isfinite(s[k]) for k in
                    ('start', 'playing', 'until', 'duration', 'progress', 'end')) and
                seconds - .5 <= s['duration'] < seconds + .5 and .75 <= s['progress'] <= seconds + .1 and
                type(s['gapMS']) is int and 0 <= s['gapMS'] <= 36000 and type(s['interrupted']) is bool and
                all(type(s[k]) is int and 0 <= s[k] < 10**12 for k in ('requests', 'ranged', 'bytes')), 'Invalid counters')
        if phase == 'capture':
            starts[label] = s['start']
            require(abs(s['end'] - seconds) < .1 and s['progress'] >= seconds - 1.1 and
                    0 < s['start'] <= s['playing'] and s['until'] - s['playing'] >= 3 and
                    s['requests'] >= s['ranged'] > 0 and s['bytes'] > 0, 'Missing natural playback or ranges')
            print(f"{label}: AV duration={s['duration']:.3f}s advance={s['progress']:.2f}s end={s['end']:.2f}s maxGapMs={s['gapMS']} "
                  f"stream requests={s['requests']} ranged={s['ranged']} bytesRead={s['bytes']} "
                  f"interruptedSignal={int(s['interrupted'] is True)}", flush=True)
        else:
            require(s['hashVerified'] is True and s['requests'] == s['ranged'] == 0 and s['bytes'] > 0,
                    'Missing independent local file verification')
    return report


def account(server, starts):
    # The simulator shares the runner clock. Split by native pre-listing
    # timestamps, not by guessing how many DAV operations one play performs.
    groups = {label: [] for label in (*LIVE, 'unassignedEast', 'unassignedWest', 'unassigned')}
    for read in server.reads:
        folder = next((name for name in ('East', 'West') if read.path.startswith('/' + name)), '')
        label = max((key for key in starts if starts[key] <= read.at), key=starts.get, default='unassigned' + folder)
        groups[label].append(read)
    print(f'Origin requests={len(server.reads)} failures={len(server.errors)}; payload counts completed writes, '
          'CL counts promised bytes including cancelled tails', flush=True)
    for label, reads in groups.items():
        if not reads:
            continue
        media = [r for r in reads if r.purpose == 'media']
        parts = []
        for kind in ('media', 'prop', 'other', 'extra'):
            body = [r for r in reads if r.purpose == kind]
            name = 'PROPFIND' if kind == 'prop' else kind
            parts.append(f'{name} requests={len(body)} payload={sum(r.sent for r in body)}')
        print(f"{label}: observed {'; '.join(parts)}; media CL={sum(r.expected for r in media)} "
              f"206={sum(r.status == 206 for r in media)} complete={sum(r.sent == r.expected > 0 for r in media)} "
              f"interrupted={sum(bool(r.interrupted) for r in media)} matchingMediaTags={sum(r.versioned for r in media)} "
              f"If-Match exact={sum(r.matched for r in reads)} TLS notified={sum(r.notified for r in reads)}", flush=True)
        if label in LIVE:
            folder = 'East' if label.endswith('East') else 'West'
            size = len(server.files[f'/{folder}/Track.m4a'])
            extra = [r for r in reads if r.purpose == 'extra']
            regions = ' '.join(f'[{r.offset},{r.offset + r.sent})' for r in media[:16] if r.sent)
            interrupted = [int((r.interrupted - starts[label]) * 1000) for r in media if r.interrupted]
            arrivals = [int((r.at - starts[label]) * 1000) for r in extra]
            print(f'{label}: observed live byte regions (first 16 requests)={regions or "none"} '
                  f'interruptedAtMs={interrupted[:16]} extraAtMs={arrivals[:4]} '
                  f'extraBytes={sum(r.sent for r in extra)} sizeBytes={size}', flush=True)
    return groups


def verify(server, groups, songs):
    require(not server.errors and sum(len(groups[key]) for key in LIVE) == len(server.reads) == len(server.calls),
            'Unverified DAV request or transfer failure')
    extras = 0
    for label in LIVE:
        folder = 'East' if label.endswith('East') else 'West'
        path = f'/{folder}/Track.m4a'
        size = len(server.files[path])
        sample = songs[label]
        reads = groups[label]
        media = [r for r in reads if r.purpose == 'media']
        extra = [r for r in reads if r.purpose == 'extra']
        require(any(r.purpose == 'prop' and r.status == 207 for r in reads), 'Missing authenticated listing')
        require(0 < len(media) <= sample['requests'] and 0 < sum(r.status == 206 for r in media) <= sample['ranged'] and
                all(r.path == path and r.status in (200, 206) and 0 < r.expected <= size and
                    (r.sent == r.expected or r.interrupted) for r in media) and
                sample['bytes'] <= sum(r.sent for r in media), 'Unexplained stream reads')
        require(len(extra) <= int(label.startswith('on')), 'Unexpected extra request')
        if extra:
            request = extra[0]
            require(request.path == path and request.matched and request.notified and request.status == 200 and
                    request.sent == request.expected == size, 'Not one exact complete recording')
            require(sample['interrupted'] is True and
                    any(r.status == 206 and r.sent > 0 and 0 < r.interrupted < request.at for r in media),
                    'Missing native interruption or peer-interrupted live range before extra request')
            delay = request.at - sample['playing']
            print(f'{label}: observed authenticated whole If-Match GET after interruption, sampled playing={delay:.3f}s; '
                  f'extraBytes={request.sent} sizeBytes={size}', flush=True)
            require(delay >= 3 and request.at <= sample['until'], 'Extra request outside continuous play window')
            extras += 1
    require(extras > 0, 'No interrupted-read fallback exercised')


class PairDAV(MeasuredDAV):
    def handle(self):
        # get_request already accepted TCP. TLS is performed lazily on read.
        # Record only whether a request reached our handler. No peer details,
        # raw exceptions, additional I/O or changes to the response timing.
        at = time.time()
        try:
            super().handle()
        finally:
            if not hasattr(self, 'read'):
                with self.server.lock:
                    self.server.before_http.append(at)


def run(root, device, nonce, _files, _baseline):
    files = replay.ordinary(root)
    starts = {}
    server = None
    try:
        with replay.fixture(root, device, nonce, files, PairDAV) as (server, env):
            server.before_http = []
            server.reads, server.lock, server.claimed = [], threading.Lock(), set()
            env['WIFI'] = '1'
            for path, data in files.items():
                env[path.split('/')[1].upper() + '_SIZE'] = str(len(data))
            print('One installation: Off, On (simulated Wi-Fi on TLS loopback), live repeat', flush=True)
            live = play(root, env, 'capture', starts)
    finally:
        if server is not None:
            if hasattr(server, 'before_http'):
                print(f'Origin accepted sockets without HTTP={len(server.before_http)}', flush=True)
                for at in sorted(server.before_http)[:12]:
                    eligible = [key for key in LIVE if key in starts and starts[key] <= at]
                    if eligible:
                        label = max(eligible, key=starts.get)
                        print(f'{label}: accepted socket without HTTP at +{int((at - starts[label]) * 1000)}ms', flush=True)
            groups = account(server, starts)  # handlers joined, including cancellations
    verify(server, groups, live['songs'])
    offline = replay.offline(root, env, server.server_address, play=play)
    require(live['pid'] != offline['pid'], 'Same test process')
    for folder, source in [('East', 'repeatEast'), ('West', 'onWest')]:
        song = offline['songs']['offline' + folder]
        require(song['id'] == live['songs'][source]['id'] and song['bytes'] == len(files[f'/{folder}/Track.m4a']),
                'Recording changed at relaunch')
    # Do not announce a verified replay until both IDs, the new PID and the
    # independently controlled provider tripwire have all been checked.
    print('Offline: distinct process, same two recordings, server stopped; both plays combined: '
          '0 provider connection attempts, 0 payload bytes; TCP tripwire positive control passed', flush=True)
    for folder in ('East', 'West'):
        song = offline['songs']['offline' + folder]
        path = f'/{folder}/Track.m4a'
        extra = sum(r.sent for r in server.reads if r.path == path and r.purpose == 'extra')
        print(f"offline{folder}: SHA256 verified=yes verifiedBytes={song['bytes']} duration={song['duration']:.3f}s "
              f"AV advance={song['progress']:.3f}s totalLiveExtraBytes={extra} sizeBytes={len(files[path])}", flush=True)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    replay.DEADLINE = time.monotonic() + 30 * 60
    try:
        require(not sys.argv[1:], 'Unexpected replay arguments')
        replay.fresh(replay.runner_temp(), perform=run)
    except Exception as error:
        # Never forward a tool exception, command, path or arbitrary error text.
        known = ('Replay deadline reached', 'Test missing or skipped', 'Provider detector did not start',
                 'Provider connection attempted, or detector failed', 'Provider detector unavailable')
        reason = next((message for message in known if error.args == (message,)), 'Wi-Fi replay proof failed')
        raise SystemExit(reason) from None
