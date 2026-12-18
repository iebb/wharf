"""After a green ordinary proof only: WHARF_WIFI_PROOF_GREEN=1 python3 -I -B .github/scripts/wifi-stops.py"""
import array
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import secrets
import select
import signal
import ssl
import sys
import threading
import time
import wave

if __name__ == '__main__' and (sys.argv[1:] or os.environ.get('WHARF_WIFI_PROOF_GREEN') != '1' or
                               not sys.flags.isolated or not sys.dont_write_bytecode):
    sys.exit('Wi-Fi stops disabled: requires the ordinary green proof first')

# Reuse the ordinary proof's authenticated range pacing and one-request
# accounting, never its media, runner, simulator, or playback tests.
try:
    spec = importlib.util.spec_from_file_location('wifi_replay', Path(__file__).resolve().with_name('wifi-replay.py'))
    wifi = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = wifi
    spec.loader.exec_module(wifi)
    replay = wifi.replay
except Exception:
    sys.exit('Wi-Fi stop helpers unavailable')


CONTROLS = ('pause', 'skip', 'clear', 'rapid', 'changed', 'restricted', 'off')
TARGETS = ('rapidNext', 'skipNext')
ABORTS = ('skip', 'pause', 'clear', 'off')
NAMES = CONTROLS + TARGETS + ('clean',)
PATHS = {name: '/East/' + name + '.m4a' for name in NAMES}
STEPS = CONTROLS + ('retry', 'clean', 'environment')
FAILURES = set('''environment storage credentials listing player clock counters interruption partial terminal
                  operation noInterruption noProof retry'''.split())
CLOSED = (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, ssl.SSLEOFError, ssl.SSLZeroReturnError)


class Answered(Exception):
    """Do not let DAV.serve count a rejection or partial response as a full span."""


class StopsDAV(wifi.MeasuredDAV):
    def prop(self, path):
        # Keep DAV's authentication, object properties and depth handling. Expand
        # the folder listing so each play (including both skip targets) is unique.
        if self.path.rstrip('/') == '/East' and path == '/East/' + self.server.filename:
            return ''.join(map(super().prop, self.server.files))
        return super().prop(path)

    def do_GET(self):
        try:
            super().do_GET()
        except Answered:
            pass

    def respond(self, status, data=b'', **headers):
        origin = self.server
        if self.read.purpose == 'extra' and status == 200:
            # MeasuredDAV already checked the one exact old If-Match, and
            # replay.DAV authenticated the saved account before dispatch here.
            if self.path == PATHS['changed']:
                origin.files[self.path] = origin.replacement
                origin.tags[self.path] = '"' + hashlib.sha256(origin.replacement).hexdigest() + '"'
                super().respond(412, ETag=origin.tags[self.path])
                raise Answered
            if self.path == PATHS['restricted']:
                headers['Cache_Control'] = 'no-store'
        elif self.read.purpose == 'media' and self.path in (PATHS[n] for n in TARGETS):
            # Skip destinations must play normally but never become cache entries.
            headers['Cache_Control'] = 'no-store'
        return super().respond(status, data, **headers)

    def peer_closed(self, interval):
        if not select.select([self.connection], [], [], interval)[0]:
            return False
        if self.connection.recv(1):
            raise RuntimeError('Unexpected request body')
        return True

    def write_payload(self, data):
        read = self.read
        if read.purpose == 'media' and read.status == 206 and read.offset < 4096 and len(data) > 65536:
            # Give AV a full second (including MeasuredDAV's 200 ms) to
            # switch to the tail index after its first 32 KiB. If it stays,
            # continue the very same response from read.sent to the end.
            try:
                read.sent += self.wfile.write(data[:32768])
                if self.peer_closed(.8):
                    read.interrupted = time.time()
                    return
            except CLOSED:
                read.interrupted = time.time()
                return
        if read.purpose != 'extra' or read.status != 200:
            return super().write_payload(data)
        # Continue offering the entire authenticated representation. Only peer
        # EOF/reset counts, never a timeout, app marker or server-side cutoff.
        try:
            while read.sent < len(data):
                read.sent += self.wfile.write(data[read.sent:read.sent + 4096])
                self.server.first_write.setdefault(read.path, time.time())
                if read.sent < len(data) and self.peer_closed(.08):
                    read.interrupted = time.time()
                    raise Answered
        except CLOSED:
            read.interrupted = time.time()
            raise Answered from None


def checkpoint(output):
    for token in re.findall(rb'\bWHARF_STOP_(?:STEP|FAILURE) ([A-Za-z]{1,16})\b', output)[:12]:
        if token.decode() in STEPS or token.decode() in FAILURES:
            print('Wi-Fi stop checkpoint:', token.decode(), flush=True)


def reads_for(server, name, retry_start=None):
    # Same path, distinct sessions. Never credit the first session with media
    # bytes or a conditional request from Try Again, even on test failure.
    path = PATHS['pause' if name == 'retry' else name]
    reads = [r for r in server.reads if r.path == path]
    if name in ('pause', 'retry') and retry_start is not None:
        reads = [r for r in reads if (r.at >= retry_start) == (name == 'retry')]
    return ([r for r in reads if r.purpose == kind] for kind in ('media', 'extra'))


def summary(server, report):
    print(f'Stop DAV: PROPFIND={server.calls.count("PROPFIND")} errors={len(server.errors)}', flush=True)
    start = report.get('retryStart') if type(report) is dict else None
    if type(start) not in (int, float) or not math.isfinite(start):
        start = None
    for name in (('pause', 'retry') + NAMES[1:] if start is not None else NAMES):
        live, extra = reads_for(server, name, start)
        print(f'{name}: live GET={len(live)} ranges={sum(r.status == 206 for r in live)} '
              f'written={sum(r.sent for r in live)} peerClose={sum(bool(r.interrupted) for r in live)}; '
              f'If-Match GET={len(extra)} exact={sum(r.matched for r in extra)} written={sum(r.sent for r in extra)} '
              f'peerClose={sum(bool(r.interrupted) for r in extra)} preconditionFailed={sum(r.status == 412 for r in extra)}',
              flush=True)


def verify_sample(sample):
    wifi.require(all(type(sample[k]) in (int, float) and math.isfinite(sample[k])
                     for k in ('playing', 'advance', 'statsStart', 'statsEnd')) and
                 0 < sample['advance'] <= 40 and 0 < sample['playing'] <= sample['statsStart'] <= sample['statsEnd'] and
                 all(type(sample[k]) is int and 0 <= sample[k] < 10**12
                     for k in ('bytes', 'requests', 'ranged', 'firstWrite', 'partial')) and
                 sample['requests'] >= sample['ranged'] > 0 and sample['bytes'] > 0, 'Invalid sample')


def verify_live(live, sample):
    # An observation is not a teardown fence. All reads must be valid, but a
    # normal range opened after stats cannot count against the earlier snapshot.
    # Conditional requests are counted separately right through server shutdown.
    opened = [r for r in live if r.at <= sample['statsStart']]
    wifi.require(any(r.status == 206 and r.sent for r in opened) and
                 all(r.status in (200, 206) and r.versioned and (r.sent == r.expected or r.interrupted) for r in live) and
                 len(opened) <= sample['requests'] and sum(r.status == 206 for r in opened) <= sample['ranged'] and
                 0 < sample['bytes'] <= sum(r.sent for r in live if r.at <= sample['statsEnd']), 'Unexplained live reads')


def verify_stop(server, report, name):
    require = wifi.require
    live, extra = reads_for(server, name, report.get('retryStart'))
    leg = report['stops'][name]
    before, action, after = leg['before'], leg['action'], leg['after']
    for sample in (before, after):
        verify_sample(sample)
    require(type(action) in (int, float) and before['statsEnd'] <= action <= after['playing'] and
            after['advance'] >= 3.5, 'No continuation')
    if name == 'pause' and 'retryStart' in report:
        start = report['retryStart']
        require(type(start) in (int, float) and start >= after['playing'] + 3.4, 'Invalid retry boundary')
    skipping = name in ('rapid', 'skip')
    verify_live(live, before if skipping else after)
    if skipping:
        target, unexpected = reads_for(server, name + 'Next')
        verify_live(target, after)
        require(not unexpected and all(r.at >= action for r in target), 'Unexpected target GET')
    cutoff = extra[0].at if extra else action
    require(any(r.status == 206 and 0 < r.sent < r.expected and 0 < r.interrupted < cutoff for r in live),
            'Missing interrupted live range')
    abort = ''
    if name == 'rapid':
        require(not extra and .6 <= before['advance'] < 2 and action - before['playing'] < 2, 'Grace skip')
    else:
        require(len(extra) == 1 and before['advance'] >= 3, 'Missing or repeated refill')
        wire = extra[0]
        require(wire.matched and before['playing'] + 3 <= wire.at <= action, 'Early or invalid request')
        if name in ABORTS:
            require(wire.status == 200 and wire.versioned and not wire.notified and
                    wire.at <= server.first_write.get(wire.path, 0) <= action <= wire.interrupted < action + 2 and
                    0 < before['firstWrite'] < before['partial'] <= wire.sent < wire.expected == len(server.files[wire.path]),
                    'Not an in-flight client abort')
            abort = f'serverBytes={wire.sent}/{wire.expected} peerCloseMs={int((wire.interrupted - action) * 1000)} '
        elif name == 'changed':
            require(wire.status == 412 and not wire.sent, 'Version accepted')
        else:
            require(wire.status == 200 and wire.versioned and wire.at <= wire.interrupted and
                    wire.sent < wire.expected, 'No-store accepted')
    print(f"{name}: AV beforeMs={int(before['advance'] * 1000)} afterMs={int(after['advance'] * 1000)} "
          f"firstBytes={before['firstWrite']} partialBytes={before['partial']} {abort}entries=0 remainingBytes=0 "
          f"staging=0 released=1", flush=True)


def verify_retry(server, report):
    start = report['retryStart']
    retry = report['retry']
    sample = retry['play']
    verify_sample(sample)
    live, extra = reads_for(server, 'retry', start)
    verify_live(live, sample)
    wifi.require(start <= sample['playing'] and sample['advance'] >= 3.5 and type(retry['passive']) is bool and
                 (not retry['passive'] or sample['bytes'] >= len(server.files[PATHS['pause']])) and
                 not extra, 'Unproved retry or second conditional GET')
    print(f"retry: new live session AV advanceMs={int(sample['advance'] * 1000)} live GET={len(live)} "
          f"passiveVerified={int(retry['passive'])} disabled=1 grants=0 If-Match GET=0 entries=0 staging=0", flush=True)


def verify(server, report):
    require = wifi.require
    # Keep the first leg visible even if a later request fails global accounting.
    verify_stop(server, report, 'pause')
    verify_retry(server, report)
    require(not server.errors and len(server.calls) == len(server.reads) and set(report['stops']) == set(CONTROLS) and
            'failure' not in report and any(r.purpose == 'prop' and r.status == 207 for r in server.reads) and
            server.calls.count('GET') == sum(r.purpose in ('media', 'extra') for r in server.reads) and
            server.calls.count('PROPFIND') + server.calls.count('GET') == len(server.calls), 'Origin or report')
    for name in CONTROLS[1:]:
        verify_stop(server, report, name)
    live, extra = reads_for(server, 'clean')
    sample = report['clean']
    verify_sample(sample)
    size = len(server.files[PATHS['clean']])
    require(not extra and 3.5 <= sample['advance'] <= 4.1 and 0 < len(live) <= sample['requests'] and
            0 < sum(r.status == 206 for r in live) <= sample['ranged'] and
            all(r.status in (200, 206) and r.versioned and not r.interrupted and r.sent == r.expected for r in live) and
            size <= sample['bytes'] == sum(r.sent for r in live), 'Not a clean passive capture')
    print(f"clean: AV advanceMs={int(sample['advance'] * 1000)} verifiedBytes={size} cleared=1", flush=True)


def progress(env):
    # Xcode can drop failure stdout. Never use this file to satisfy launch_test or verify.
    try:
        home = Path(replay.command(*replay.SIM, 'get_app_container', env['DEVICE'], 'ad.neko.wharf', 'data'))
        path = home / 'Library' / 'Caches' / f"Replay-{env['RUN']}-stop-progress.json"
        with path.open('rb') as source:
            data = source.read(32769)
        if len(data) <= 32768:
            return json.loads(data)
    except Exception:
        pass
    return None


def diagnostics(server, report):
    step, failure = report.get('step'), report.get('failure')
    if step in STEPS and failure in FAILURES:
        if step in CONTROLS and failure == 'noInterruption':
            print(f'{step}: stop not exercised (no native live interruption); proof incomplete', flush=True)
        elif failure == 'noProof':
            print(f'{step}: capture refused the live evidence before the stop', flush=True)
        else:
            print(f'{step}: native assertion failed: {failure}', flush=True)
    print('Incomplete suite: checking earlier observations only', flush=True)
    for name in CONTROLS:
        if name not in report['stops']:
            break
        verify_stop(server, report, name)
        if name == 'pause' and 'retry' in report:
            verify_retry(server, report)


def media_and_index(audio):
    # Keep every AAC packet at its encoded offset. Like wifi-tagged.py,
    # retire an early movie box in place; leave the index at EOF so AV can
    # request it independently. No synthetic reads, seeks or shortened bodies.
    body, movie = bytearray(), None
    pos = 0
    while pos < len(audio):
        size = int.from_bytes(audio[pos:pos + 4], 'big')
        kind = audio[pos + 4:pos + 8]
        if size == 1:
            size = int.from_bytes(audio[pos + 8:pos + 16], 'big')
        elif size == 0:
            size = len(audio) - pos
            audio = audio[:pos] + size.to_bytes(4, 'big') + audio[pos + 4:]
        replay.require(8 <= size <= len(audio) - pos, 'Invalid media box')
        atom = audio[pos:pos + size]
        pos += size
        if kind == b'moov':
            replay.require(movie is None, 'Multiple indexes')
            movie = atom
            if pos < len(audio):
                body += size.to_bytes(4, 'big') + b'free' + bytes(size - 8)
        else:
            body += atom
    replay.require(movie and len(body) > 65536, 'Missing or early movie index')
    return bytes(body), movie


def perform(root, device, nonce, _files, _baseline):
    # Independent of ordinary(): new AAC encodes, pitches, durations and paths.
    pitch = 240 + secrets.randbelow(40)
    durations = {name: 18 + i for i, name in enumerate(CONTROLS + TARGETS)}
    songs = {PATHS[name]: media_and_index(replay.tone(root, name, pitch + i * 47, seconds))
             for i, (name, seconds) in enumerate(durations.items())}
    files = {path: body + index for path, (body, index) in songs.items()}
    replaced = PATHS['changed']
    alternate = media_and_index(replay.tone(root, 'alternate', pitch + 530, durations['changed']))
    size = max(len(files[replaced]), sum(map(len, alternate))) + 8

    def pad(body, index):
        # Keep both versions playable at equal length, with the index last.
        count = size - len(body) - len(index)
        return body + count.to_bytes(4, 'big') + b'free' + bytes(count - 8) + index

    files[replaced], replacement = pad(*songs[replaced]), pad(*alternate)
    replay.require(files[replaced] != replacement and len(files[replaced]) == len(replacement) and
                   all(65536 < len(data) <= 1 << 20 for data in files.values()), 'Invalid stop media')
    # A separate real AAC longer than grace but small enough for one 32 KiB write.
    durations['clean'] = 4
    pcm = array.array('h', (int(4000 * math.sin(math.tau * (pitch + 600) * i / 44100)) for i in range(44100)))
    with wave.open(str(root / 'clean.wav'), 'wb') as audio:
        audio.setparams((1, 2, 44100, 0, 'NONE', ''))
        audio.writeframes(pcm.tobytes() * durations['clean'])
    replay.command('/usr/bin/afconvert', '-f', 'm4af', '-d', 'aac', '-b', '32000', root / 'clean.wav', root / 'clean.m4a')
    clean = files[PATHS['clean']] = (root / 'clean.m4a').read_bytes()
    replay.require(0 < len(clean) < 32768, 'Invalid passive control')
    server = report = None
    try:
        with replay.fixture(root, device, nonce, files, handler=StopsDAV) as (server, env):
            server.reads, server.lock, server.claimed = [], threading.Lock(), set()
            server.first_write, server.replacement = {}, replacement
            env.update(WIFI_STOPS='1', AUTH_FILE=str(root / 'auth'), CLEAN_DIGEST=hashlib.sha256(clean).hexdigest(),
                       PAUSE_DIGEST=hashlib.sha256(files[PATHS['pause']]).hexdigest())
            for name in NAMES:
                env[name.upper() + '_SIZE'] = str(len(files[PATHS[name]]))
                env[name.upper() + '_SECONDS'] = str(durations[name])
            report = replay.launch_test(root, env, 'stops', 'WiFiStopTests/stops()', checkpoint=checkpoint)
    finally:
        if server is not None:
            observed = report if report is not None else progress(env)
            summary(server, observed)  # All handlers have joined. Include all late attempts.
            if report is None:
                try:
                    diagnostics(server, observed)
                except Exception:
                    print('Wi-Fi stop checkpoint unavailable or unverified', flush=True)
    verify(server, report)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    try:
        replay.fresh(replay.runner_temp(), perform=perform)
    except Exception:
        sys.exit('Wi-Fi stop proof failed')  # No command, path, exception or raw test output.
    print('Wi-Fi stop proof passed', flush=True)
