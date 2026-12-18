"""Opt-in ordinary M4A evidence, after build-for-testing. No shared simulator or external origin."""
from dataclasses import dataclass
import importlib.util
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
require = replay.require
LIVE = ('offEast', 'offWest', 'onEast', 'onWest', 'repeatEast')
LOCAL = ('offlineEast', 'offlineWest')
SELECTOR = 'WiFiReplayTests/play()'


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
    # Never forward raw test or tool output. Recover partial evidence if one
    # song failed before Swift could write a successful native report.
    for name, msec in re.findall(rb'WHARF_WIFI_START ([A-Za-z]{1,16}) (\d{13})\b', output)[:8]:
        label = name.decode()
        if label in LIVE:
            starts[label] = int(msec) / 1000
    for marker in re.findall(rb'WHARF_WIFI_WIRE (ready|sent|headers|body|eof)\b', output)[:16]:
        print('Refill wire:', marker.decode(), flush=True)
    notes = set(b'''interrupted claimed wireFailed stored duplicate rejected noVersion claimFailed stopped noProof
                    commitFailed inspectFailed storeFailed digestFailed policy listing stream player clock counters
                    commit identity local operation'''.split())
    for name, code in re.findall(rb'WHARF_WIFI_NOTE ([A-Za-z]{1,16}) ([A-Za-z]{1,20})\b', output)[:48]:
        if name.decode() in LIVE + LOCAL and code in notes:
            print(f'{name.decode()}: {code.decode()}', flush=True)
    for row in re.findall(rb'WHARF_WIFI_OBS ([A-Za-z]{1,16})' + rb' (\d{1,12})' * 6 + rb'\b', output)[:8]:
        label = row[0].decode()
        if label in LIVE + LOCAL:
            progress, gap, requests, ranged, payload, copies = map(int, row[1:])
            print(f'{label}: advanceMs={progress} maxGapMs={gap} requests={requests} ranged={ranged} '
                  f'bytes={payload} copies={copies}', flush=True)


def play(root, env, phase, starts=None):
    if starts is None:
        starts = {}
    report = replay.launch_test(root, env, phase, SELECTOR, lambda output: diagnostics(output, starts))
    labels = LIVE if phase == 'capture' else LOCAL
    songs = report['songs']
    require(report['phase'] == phase and set(songs) == set(labels), 'Incomplete playback evidence')
    for label in labels:
        s = songs[label]
        seconds = 12 if label.endswith('East') else 17
        require(.75 <= s['progress'] <= seconds + .1 and 0 <= s['gapMS'] <= 36000 and
                all(type(s[k]) is int and 0 <= s[k] < 10**12 for k in ('requests', 'ranged', 'bytes')), 'Invalid counters')
        if phase == 'capture':
            starts[label] = s['start']
            require(abs(s['end'] - seconds) < .1 and s['progress'] >= seconds - 1.1 and
                    s['requests'] >= s['ranged'] > 0 and s['bytes'] > 0, 'Missing natural playback or ranges')
            print(f"{label}: AV advance={s['progress']:.2f}s end={s['end']:.2f}s maxGapMs={s['gapMS']} "
                  f"stream requests={s['requests']} ranged={s['ranged']} bytesRead={s['bytes']} "
                  f"interruptedSignal={int(s['interrupted'] is True)}", flush=True)
        else:
            print(f"{label}: AV advance={s['progress']:.2f}s localFileBytes={s['bytes']} SHA256 verified", flush=True)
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
        print(f"{label}: {'; '.join(parts)}; media CL={sum(r.expected for r in media)} "
              f"206={sum(r.status == 206 for r in media)} complete={sum(r.sent == r.expected > 0 for r in media)} "
              f"interrupted={sum(bool(r.interrupted) for r in media)} matchingMediaTags={sum(r.versioned for r in media)} "
              f"If-Match exact={sum(r.matched for r in reads)} TLS notified={sum(r.notified for r in reads)}", flush=True)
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
            require(any(r.status == 206 and r.sent > 0 and 0 < r.interrupted < request.at for r in media),
                    'No peer-interrupted live range before extra request')
            delay = request.at - sample['playing']
            print(f'{label}: authenticated whole If-Match GET after interruption, sampled playing={delay:.3f}s; '
                  f'extra={request.sent} knownSize={size}', flush=True)
            require(delay >= 3 and request.at <= sample['until'], 'Extra request outside continuous play window')
            extras += 1
    require(extras > 0, 'No interrupted-read fallback exercised')


def run(root, device, nonce, _files, _baseline):
    files = replay.ordinary(root)
    starts = {}
    server = None
    try:
        with replay.fixture(root, device, nonce, files, MeasuredDAV) as (server, env):
            server.reads, server.lock, server.claimed = [], threading.Lock(), set()
            env['WIFI'] = '1'
            for path, data in files.items():
                env[path.split('/')[1].upper() + '_SIZE'] = str(len(data))
            print('One installation: Off, On (simulated Wi-Fi on TLS loopback), live repeat', flush=True)
            live = play(root, env, 'capture', starts)
    finally:
        if server is not None:
            groups = account(server, starts)  # handlers joined, including cancellations
    verify(server, groups, live['songs'])
    offline = replay.offline(root, env, server.server_address, play=play)
    require(live['pid'] != offline['pid'], 'Same test process')
    for folder, source in [('East', 'repeatEast'), ('West', 'onWest')]:
        song = offline['songs']['offline' + folder]
        require(song['id'] == live['songs'][source]['id'] and song['bytes'] == len(files[f'/{folder}/Track.m4a']),
                'Recording changed at relaunch')
    print('Offline: distinct process, same two recordings, server stopped; both plays combined: '
          '0 provider attempts, 0 payload bytes; TCP tripwire positive control passed', flush=True)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    replay.DEADLINE = time.monotonic() + 30 * 60
    try:
        require(not sys.argv[1:], 'Unexpected replay arguments')
        replay.fresh(replay.runner_temp(), perform=run)
    except RuntimeError as error:
        raise SystemExit(str(error)) from None
    except Exception as error:
        raise SystemExit('Wi-Fi replay failed: ' + type(error).__name__) from None
