"""One opt-in queue handoff after build-for-testing. No replay, retries or shared device."""
import array
import importlib.util
import math
from pathlib import Path
import re
import signal
import ssl
import sys
import threading
import wave

spec = importlib.util.spec_from_file_location('wifi_replay', Path(__file__).resolve().with_name('wifi-replay.py'))
wifi = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = wifi
spec.loader.exec_module(wifi)
replay = wifi.replay
require = replay.require
FIRST, SECOND = '/East/Track.m4a', '/West/Track.m4a'
CLOSED = (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError, ssl.SSLZeroReturnError)
WIRE = set(b'''enter setup built starting preparing unavailable ready sent headers body eof pathDenied
               notViable flushed cancel returned'''.split())
EVENTS = set('''start playing next ended reserved reserveBusy reserveMissed reserveFailed attached attachFailed
                interrupted claimed claimFailed cancelled stopped bridgeEnd released wireFailed stored noProof noVersion rejected
                duplicate inspectFailed digestFailed commitFailed storeFailed'''.split())


class Rejected(Exception):
    """Stop DAV.serve before its successful-span accounting."""


class HandoffDAV(wifi.MeasuredDAV):
    def handle_one_request(self):
        try:
            super().handle_one_request()
        except CLOSED:
            # Cancellation may precede even the HTTP request line. Do not
            # swallow a malformed request, auth failure, timeout or TLS alert.
            if getattr(self, 'raw_requestline', None):
                raise
            self.close_connection = True

    def do_GET(self):
        try:
            super().do_GET()
        except Rejected:
            pass

    def respond(self, status, data=b'', **headers):
        if self.read.purpose == 'extra' and status == 200:
            # MeasuredDAV already required a single exact authenticated If-Match.
            # If the request beats Next, it must still never deliver media.
            try:
                super().respond(412)
            except CLOSED:
                pass
            raise Rejected
        return super().respond(status, data, **headers)


def media(root):
    # Same size class and AV range pacing as the interrupted twelve-second song.
    first = replay.tone(root, 'outgoing', 390, 12)
    pcm = array.array('h', (int(4000 * math.sin(math.tau * 870 * i / 44100)) for i in range(44100)))
    with wave.open(str(root / 'incoming.wav'), 'wb') as audio:
        audio.setparams((1, 2, 44100, 0, 'NONE', ''))
        audio.writeframes(pcm.tobytes() * 4)
    replay.command('/usr/bin/afconvert', '-f', 'm4af', '-d', 'aac', '-b', '32000', root / 'incoming.wav', root / 'incoming.m4a')
    second = (root / 'incoming.m4a').read_bytes()
    require(0 < len(second) < 32768 and 65536 < len(first) <= 1 << 20, 'Media class')
    return {FIRST: first, SECOND: second}


def timeline(marks):
    times = {}
    for item, name, ms in marks:
        if type(item) is int and item in (1, 2) and name in EVENTS and type(ms) is int and 0 <= ms <= 60000:
            times.setdefault((item, name), ms)
            print(f'Handoff item={item} {name} ms={ms}', flush=True)
    for label, start, finish in [('dispatch', (1, 'claimed'), (1, 'next')),
                                 ('release', (1, 'claimed'), (1, 'released')),
                                 ('reservation', (1, 'next'), (2, 'reserved')),
                                 ('startup', (1, 'next'), (2, 'playing'))]:
        if start in times and finish in times:
            print(f'Handoff {label}Ms={times[finish] - times[start]}', flush=True)


def diagnostics(output):
    for marker in re.findall(rb'WHARF_WIFI_WIRE ([a-zA-Z0-9]{1,32})\b', output)[:32]:
        if marker in WIRE:
            print('Handoff wire:', marker.decode(), flush=True)
    rows = re.findall(rb'WHARF_HANDOFF ([12]) ([a-zA-Z]{1,20}) (\d{1,5})\b', output)
    timeline((int(item), code.decode(), int(ms)) for item, code, ms in rows[:64])
    for entries, writer, pending in re.findall(rb'WHARF_HANDOFF_STORE (\d{1,2}) ([01]) ([01])\b', output)[:1]:
        print(f'Handoff entries={int(entries)} writer={int(writer)} pending={int(pending)}', flush=True)
    for code in re.findall(rb'WHARF_HANDOFF_FAILURE (environment|storage|credentials|listing|player|clock|counters|entry|digest|operation)\b', output)[:1]:
        print('Handoff failure:', code.decode(), flush=True)


def launch(root, env):
    # The shared command calls checkpoint on failure only. Inspect its captured
    # stdout on success too; never print raw Xcode output or launch variables.
    command = replay.command

    def observed(*args, **kwargs):
        output = command(*args, **kwargs)
        if args[:2] == ('xcodebuild', 'test-without-building'):
            diagnostics(output.encode())
        return output

    replay.command = observed
    try:
        return replay.launch_test(root, env, 'handoff', 'WiFiHandoffTests/handoff()', checkpoint=diagnostics)
    finally:
        replay.command = command


def verify(report, server):
    marks = report['marks']
    timeline((m['item'], m['name'], m['ms']) for m in marks)
    events = [(m['item'], m['name']) for m in marks]

    def once(item, code):
        require(events.count((item, code)) == 1, 'Missing or repeated event')
        return events.index((item, code))

    claim, skip = once(1, 'claimed'), once(1, 'next')
    released = once(1, 'released')
    require(once(1, 'reserved') < once(1, 'attached') < once(1, 'interrupted') < claim < skip and
            once(1, 'playing') < claim < once(1, 'wireFailed') < once(1, 'bridgeEnd') < released and
            claim < once(1, 'stopped') < released and
            max(skip, released) < once(2, 'reserved') < once(2, 'attached') < once(2, 'stored') <
            once(2, 'bridgeEnd') < once(2, 'released') and skip < once(2, 'playing') < once(2, 'ended') and
            not {(1, 'stored'), (2, 'claimed'), (2, 'interrupted'), (2, 'reserveMissed')}.intersection(events), 'Writer handoff')
    dispatch = marks[skip]['ms'] - marks[claim]['ms']
    startup = marks[once(2, 'playing')]['ms'] - marks[skip]['ms']
    require(0 <= dispatch <= 250 and 0 <= startup <= 2000 and 2900 <= report['firstMS'] < 12000 and
            3500 <= report['secondMS'] <= 4100, 'Playback timing')
    require(not server.errors and len(server.calls) == len(server.reads), 'DAV failure')
    extra = [r for r in server.reads if r.purpose == 'extra']
    require(len(extra) <= 1 and all(r.path == FIRST and r.matched and r.status == 412 and not r.sent for r in extra),
            'Unexpected refill')
    for path, key in ((FIRST, 'first'), (SECOND, 'second')):
        live = [r for r in server.reads if r.path == path and r.purpose == 'media']
        require(any(r.status == 206 and r.sent for r in live) and all(r.versioned and r.status in (200, 206) for r in live),
                'Missing live stream')
        stats = report[key]
        sent = sum(r.sent for r in live)
        if key == 'first':
            require(0 < stats['bytes'] <= sent and any(r.status == 206 and 0 < r.sent < r.expected and
                    0 < r.interrupted < report['claimWall'] for r in live), 'Missing peer-interrupted range')
        else:
            require(all(not r.interrupted and r.sent == r.expected for r in live) and len(live) <= stats['requests'] and
                    sum(r.status == 206 for r in live) <= stats['ranged'] and len(server.files[path]) <= stats['bytes'] == sent,
                    'Not clean passive media')
    print(f"Handoff firstAdvanceMs={int(report['firstMS'])} "
          f"secondAdvanceMs={int(report['secondMS'])} verifiedBytes={len(server.files[SECOND])} entries=1 active=0 staging=0")


def run(root, device, nonce, _files, _baseline):
    files = media(root)
    server = None
    try:
        with replay.fixture(root, device, nonce, files, HandoffDAV) as (server, env):
            server.reads, server.lock, server.claimed = [], threading.Lock(), set()
            env.update(WIFI_HANDOFF='1', AUTH_FILE=str(root / 'auth'), EAST_SIZE=str(len(files[FIRST])),
                       WEST_SIZE=str(len(files[SECOND])))
            report = launch(root, env)
    finally:
        if server is not None:
            for i, path in enumerate((FIRST, SECOND), 1):
                live = [r for r in server.reads if r.path == path and r.purpose == 'media']
                extra = [r for r in server.reads if r.path == path and r.purpose == 'extra']
                print(f'Handoff item={i} liveGET={len(live)} written={sum(r.sent for r in live)} '
                      f'interrupted={sum(bool(r.interrupted) for r in live)} IfMatch={len(extra)} '
                      f'rejected={sum(r.status == 412 for r in extra)} extraBytes={sum(r.sent for r in extra)}', flush=True)
    verify(report, server)  # Only after joining every handler, including late attempts.


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    try:
        require(not sys.argv[1:], 'Unexpected argument')
        replay.fresh(replay.runner_temp(), perform=run)
    except Exception:
        sys.exit('Wi-Fi handoff proof failed')
