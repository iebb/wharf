"""After a green ordinary proof only: WHARF_WIFI_PROOF_GREEN=1 python3 -I -B .github/scripts/wifi-stops.py"""
import array
import hashlib
import importlib.util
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

if __name__ == '__main__' and (sys.argv[1:] or os.environ.get('WHARF_WIFI_PROOF_GREEN') != '1'):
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


CONTROLS = ('rapid', 'skip', 'pause', 'clear', 'changed', 'restricted', 'off')
TARGETS = ('rapidNext', 'skipNext')
ABORTS = ('skip', 'pause', 'clear', 'off')
NAMES = CONTROLS + TARGETS + ('clean',)
PATHS = {name: '/East/' + name + '.m4a' for name in NAMES}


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

    def write_payload(self, data):
        read = self.read
        if read.purpose != 'extra' or read.status != 200:
            return super().write_payload(data)
        # Continue offering the entire authenticated representation. Only peer
        # EOF/reset counts, never a timeout, app marker or server-side cutoff.
        try:
            while read.sent < len(data):
                read.sent += self.wfile.write(data[read.sent:read.sent + 4096])
                self.server.first_write.setdefault(read.path, time.time())
                if read.sent < len(data) and select.select([self.connection], [], [], .08)[0]:
                    if self.connection.recv(1):
                        raise RuntimeError('Unexpected request body')
                    read.interrupted = time.time()
                    raise Answered
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, ssl.SSLEOFError, ssl.SSLZeroReturnError):
            read.interrupted = time.time()
            raise Answered from None


def checkpoint(output):
    allowed = set(CONTROLS) | set('clean environment storage credentials listing player clock counters '
                                  'interruption partial terminal operation'.split())
    for token in re.findall(rb'WHARF_STOP_(?:STEP|FAILURE) ([A-Za-z]{1,16})\b', output)[:12]:
        if token.decode() in allowed:
            print('Wi-Fi stop checkpoint:', token.decode(), flush=True)


def reads_for(server, name):
    return ([r for r in server.reads if r.path == PATHS[name] and r.purpose == kind] for kind in ('media', 'extra'))


def summary(server):
    print(f'Stop DAV: PROPFIND={server.calls.count("PROPFIND")} errors={len(server.errors)}', flush=True)
    for name in NAMES:
        live, extra = reads_for(server, name)
        print(f'{name}: live GET={len(live)} ranges={sum(r.status == 206 for r in live)} '
              f'written={sum(r.sent for r in live)} peerClose={sum(bool(r.interrupted) for r in live)}; '
              f'If-Match GET={len(extra)} exact={sum(r.matched for r in extra)} written={sum(r.sent for r in extra)} '
              f'peerClose={sum(bool(r.interrupted) for r in extra)} preconditionFailed={sum(r.status == 412 for r in extra)}',
              flush=True)


def verify(server, report):
    require = replay.require
    require(not server.errors and len(server.calls) == len(server.reads) and set(report['stops']) == set(CONTROLS) and
            any(r.purpose == 'prop' and r.status == 207 for r in server.reads), 'Origin or report')
    for name in NAMES:
        live, extra = reads_for(server, name)
        if name == 'clean':
            sample = report['clean']
            size = len(server.files[PATHS[name]])
            require(not extra and 3.5 <= sample['advance'] <= 4.1 and 0 < len(live) <= sample['requests'] and
                    0 < sum(r.status == 206 for r in live) <= sample['ranged'] and
                    all(r.status in (200, 206) and r.versioned and not r.interrupted and r.sent == r.expected for r in live) and
                    size <= sample['bytes'] == sum(r.sent for r in live), 'Not a clean passive capture')
            print(f"clean: AV advanceMs={int(sample['advance'] * 1000)} verifiedBytes={size} cleared=1", flush=True)
            continue
        target = name in TARGETS
        leg = report['stops'][name.removesuffix('Next')]
        before, action, after = leg['before'], leg['action'], leg['after']
        for sample in (before, after):
            require(0 < sample['advance'] <= 40 and all(type(sample[k]) is int and 0 <= sample[k] < 10**12
                    for k in ('bytes', 'requests', 'ranged', 'partial')), 'Invalid sample')
        require(before['playing'] < action <= after['playing'] and after['advance'] >= 3.5, 'No continuation')
        counters = before if name in ('rapid', 'skip') else after
        require(any(r.status == 206 and r.sent for r in live) and
                all(r.status in (200, 206) and (r.sent == r.expected or r.interrupted) for r in live) and
                len(live) <= counters['requests'] and sum(r.status == 206 for r in live) <= counters['ranged'] and
                0 < counters['bytes'] <= sum(r.sent for r in live), 'Unexplained live reads')
        if target:
            require(not extra and all(r.at >= action for r in live), 'Unexpected target GET')
            continue
        cutoff = extra[0].at if extra else action
        require(any(r.status == 206 and 0 < r.sent < r.expected and 0 < r.interrupted < cutoff for r in live),
                'Missing interrupted live range')
        if name == 'rapid':
            require(not extra and .6 <= before['advance'] < 2 and action - before['playing'] < 2, 'Grace skip')
        else:
            require(len(extra) == 1 and before['advance'] >= 3, 'Missing or repeated refill')
            wire = extra[0]
            require(wire.matched and before['playing'] + 3 <= wire.at <= action, 'Early or invalid request')
            if name in ABORTS:
                require(wire.status == 200 and wire.at <= server.first_write[wire.path] <= action <= wire.interrupted < action + 2
                        and 0 < before['partial'] <= wire.sent < wire.expected == len(server.files[wire.path]),
                        'Not an in-flight client abort')
            elif name == 'changed':
                require(wire.status == 412 and not wire.sent, 'Version accepted')
            else:
                require(wire.status == 200 and wire.at <= wire.interrupted and wire.sent < wire.expected, 'No-store accepted')
        print(f"{name}: AV beforeMs={int(before['advance'] * 1000)} afterMs={int(after['advance'] * 1000)} "
              f"partialBytes={int(before['partial'])} entries=0 remainingBytes=0", flush=True)


def perform(root, device, nonce, _files, _baseline):
    # Independent of ordinary(): new AAC encodes, pitches, durations and paths.
    pitch = 240 + secrets.randbelow(40)
    durations = {name: 18 + i for i, name in enumerate(CONTROLS + TARGETS)}
    files = {PATHS[name]: replay.tone(root, name, pitch + i * 47, seconds) for i, (name, seconds) in enumerate(durations.items())}
    replaced = PATHS['changed']
    replacement = replay.tone(root, 'alternate', pitch + 530, durations['changed'])
    size = max(len(files[replaced]), len(replacement)) + 8

    def pad(audio):
        # A trailing ISO BMFF free box keeps both AAC encodes playable at equal length.
        count = size - len(audio)
        return audio + count.to_bytes(4, 'big') + b'free' + bytes(count - 8)

    files[replaced], replacement = pad(files[replaced]), pad(replacement)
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
    server = None
    try:
        with replay.fixture(root, device, nonce, files, handler=StopsDAV) as (server, env):
            server.reads, server.lock, server.claimed = [], threading.Lock(), set()
            server.first_write, server.replacement = {}, replacement
            env.update(WIFI_STOPS='1', AUTH_FILE=str(root / 'auth'), CLEAN_DIGEST=hashlib.sha256(clean).hexdigest())
            for name in NAMES:
                env[name.upper() + '_SIZE'] = str(len(files[PATHS[name]]))
                env[name.upper() + '_SECONDS'] = str(durations[name])
            report = replay.launch_test(root, env, 'stops', 'WiFiStopTests/stops()', checkpoint=checkpoint)
    finally:
        if server is not None:
            summary(server)  # All handlers have joined. Include all late attempts.
    verify(server, report)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    try:
        replay.fresh(replay.runner_temp(), perform=perform)
    except Exception:
        sys.exit('Wi-Fi stop proof failed')  # No command, path, exception or raw test output.
    print('Wi-Fi stop proof passed', flush=True)
