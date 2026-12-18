"""Disposable, runner-local WebDAV proof. Never write media, keys or results to the checkout."""
import array
import base64
from contextlib import contextmanager
import hashlib
import hmac
import http.server
import json
import math
import os
from pathlib import Path
import random
import re
import resource
import secrets
import select
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import wave


# The initial simulator install alone took over 7 minutes on a cold Xcode 27
# runner. Keep these infrastructure allowances independent of the player
# deadlines enforced inside WebDAVReplayTests, and leave time for cleanup.
TAGGED = sys.argv[1:] == ['--tagged']
SHORT_CONTROL = sys.argv[1:] == ['--short-control']
# Only the opt-in follow-up installs twice (fresh cache-off and cache-on devices).
DEADLINE = time.monotonic() + (40 if TAGGED else 15) * 60
HOST = '127.0.0.1'
OPENSSL = next((p for p in ('/opt/homebrew/opt/openssl@3/bin/openssl',
                            '/usr/local/opt/openssl@3/bin/openssl') if Path(p).is_file()), 'openssl')
SIM = ('xcrun', 'simctl')
DESTINATIONS = {
    'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5': ('iPhone-17-Pro', '26-5'),
    'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.2': ('iPhone-18-Pro', '27-2'),
}


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


class TaggedAccountingFailure(RuntimeError):
    """Both songs played, but their stream or origin evidence failed validation."""


def report_checkpoint(output):
    # More than one observer may report a state before the test assertion.
    # Keep the order so an earlier rejection is not hidden by the final check.
    allowed = set(b'''environment storage credentials listing streaming commit pending absent missingdigest
                     ownership counters identity opening verifying ineligible ownerfailed reservefailed
                     reservemissed sizechanged fenced attachfailed attached cancelled pollinvalid pollfailed
                     played collected inspectfailed digestfailed commitfailed ownerchanged storefailed stored
                     proofnoeof proofbody proofclose proofabort proofopen proofvalidator proofpressure proofsealed
                     proofdisk proofdigest east west badcounters baselinecounters pairrejected'''.split())
    steps = [s for s in re.findall(rb'WHARF_REPLAY_STEP ([a-z]{1,36})\b', output) if s in allowed]
    print('Replay checkpoints:', ' '.join(s.decode() for s in steps[:64]), flush=True)
    print('Last observed test step:', steps[-1].decode() if steps else 'no test marker', flush=True)
    counters = re.findall(rb'WHARF_REPLAY_COUNTS (\d{1,12}) (\d{1,12}) (\d{1,12})\b', output)
    for req, ranged, received in counters[:2]:
        print(f'Observed stream requests={int(req)} ranged={int(ranged)} bytes={int(received)}', flush=True)
    proofs = re.findall(rb'WHARF_REPLAY_PROOF (\d{1,4}) (\d{1,4}) (\d{1,10})\b', output)
    for seen, clean, staged in proofs[:2]:
        if int(clean) <= int(seen) <= 4096 and int(staged) <= 8_000_000_000:
            print(f'Observed capture reads={int(seen)} clean={int(clean)} uniqueStaged={int(staged)}', flush=True)
    for end, gap in re.findall(rb'WHARF_REPLAY_CLOCK (\d{1,8}) (\d{1,8})\b', output)[:2]:
        print(f'Observed AV endMs={int(end)} maxAdvanceGapMs={int(gap)}', flush=True)


def command(*args, checkpoint=report_checkpoint, **kwargs):
    # No command takes a private key value, password or authorization header as an argument.
    remaining = DEADLINE - time.monotonic()
    require(remaining > 0, 'Replay deadline reached')
    # Print only our allowlisted test markers, never a raw command, key,
    # HTTP header, launch environment, Xcode output or result bundle.
    try:
        result = subprocess.run(args, capture_output=True, timeout=remaining, **kwargs)
    except subprocess.TimeoutExpired as exc:
        checkpoint((exc.stdout or b'') + (exc.stderr or b''))
        raise RuntimeError(f'{Path(args[0]).name} {args[1]} reached replay deadline') from None
    tagged_phase = TAGGED and args[:2] == ('xcodebuild', 'test-without-building')
    if result.returncode or tagged_phase:
        checkpoint(result.stdout + result.stderr)
    if result.returncode:
        # Only emitted after both baseline EOFs and the cache-off policy checks.
        if tagged_phase and re.search(rb'WHARF_REPLAY_STEP baselinecounters\b', result.stdout + result.stderr):
            raise TaggedAccountingFailure('Rejected baseline stream counters')
        raise RuntimeError(f'{Path(args[0]).name} {args[1]} failed ({result.returncode})')
    return result.stdout.decode(errors='replace').strip()


def tone(root, folder, hz, seconds):
    pcm = array.array('h', (int(4000 * math.sin(math.tau * hz * i / 44100)) for i in range(44100)))
    with wave.open(str(root / 'tone.wav'), 'wb') as audio:
        audio.setparams((1, 2, 44100, 0, 'NONE', ''))
        audio.writeframes(pcm.tobytes() * seconds)
    target = root / (folder + '.m4a')
    command('/usr/bin/afconvert', '-f', 'm4af', '-d', 'aac', '-b', '96000', root / 'tone.wav', target)
    return target.read_bytes()


def tagged_flac(root, folder, title, artist, melody):
    # 24 s of stereo plucked notes, bass and soft brushes. Reuse the *encoded*
    # bytes across both cold installs, not just the same synthesis parameters.
    rate = 48000
    brush = random.Random(folder)
    phrase = array.array('h')
    for note in melody:
        hz = 440 * 2 ** ((note - 69) / 12)
        for i in range(rate // 2):
            t = i / rate
            phase = math.tau * hz * t
            level = min(1, t * 100) * (1 - 2 * t) ** 2
            pluck = 8000 * math.sin(phase) + 2500 * math.sin(3 * phase)
            bass = 6000 * math.sin(phase / 2)
            phrase.append(int(level * (pluck + brush.uniform(-500, 500))))
            phrase.append(int(level * (bass + .4 * pluck + brush.uniform(-500, 500))))
    source = root / (folder + '.wav')
    target = root / (folder + '.flac')
    with wave.open(str(source), 'wb') as audio:
        audio.setparams((2, 2, rate, 0, 'NONE', ''))
        audio.writeframes(phrase.tobytes() * 3)
    command('/usr/bin/afconvert', '-f', 'flac', '-d', 'flac', source, target)
    data = target.read_bytes()
    # Keep STREAMINFO and the unmodified audio frames. Drop any encoder
    # padding/comments; even without *any* headers the song must exceed 1 MiB.
    require(len(data) >= 42 and data[:4] == b'fLaC' and data[4] & 127 == 0 and data[5:8] == b'\0\0\x22',
            'Invalid FLAC stream')
    offset = 4
    while True:
        require(offset + 4 <= len(data), 'Truncated FLAC metadata')
        last = data[offset] & 128
        offset += 4 + int.from_bytes(data[offset + 1:offset + 4], 'big')
        if last:
            break
    frames = data[offset:]
    require(len(frames) > 1 << 20 and frames.startswith((b'\xff\xf8', b'\xff\xf9')), 'Invalid or short FLAC audio')

    def field(text):
        value = text.encode('utf-8')
        return len(value).to_bytes(4, 'little') + value

    comments = field('Replay') + (2).to_bytes(4, 'little') + field('TITLE=' + title) + field('ARTIST=' + artist)
    return b'fLaC\x00' + data[5:42] + b'\x84' + len(comments).to_bytes(3, 'big') + comments + frames


def tls(root, device):
    command(OPENSSL, 'req', '-x509', '-newkey', 'rsa:2048', '-noenc', '-sha256', '-days', '1',
            '-subj', '/CN=Disposable Replay Root', '-addext', 'basicConstraints=critical,CA:TRUE,pathlen:0',
            '-addext', 'keyUsage=critical,keyCertSign,cRLSign', '-keyout', 'root.key', '-out', 'root.pem', cwd=root)
    command(OPENSSL, 'req', '-new', '-newkey', 'rsa:2048', '-noenc', '-subj', '/CN=127.0.0.1',
            '-keyout', 'leaf.key', '-out', 'leaf.csr', cwd=root)
    (root / 'extensions').write_text('basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\n'
                                     'extendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n')
    command(OPENSSL, 'x509', '-req', '-in', 'leaf.csr', '-CA', 'root.pem', '-CAkey', 'root.key',
            '-CAcreateserial', '-days', '1', '-sha256', '-extfile', 'extensions', '-out', 'leaf.pem', cwd=root)
    (root / 'root.key').unlink()
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(root / 'leaf.pem', root / 'leaf.key')
    (root / 'leaf.key').unlink()
    command(OPENSSL, 'x509', '-in', 'root.pem', '-outform', 'DER', '-out', 'root.cer', cwd=root)
    command(*SIM, 'keychain', device, 'add-root-cert', root / 'root.cer')
    return context


class Origin(http.server.ThreadingHTTPServer):
    daemon_threads = False  # server_close joins all handlers before the second process

    def get_request(self):
        conn, addr = super().get_request()
        conn.settimeout(4)
        # Perform TLS in the request thread, not in accept(), so shutdown is bounded.
        return self.context.wrap_socket(conn, server_side=True, do_handshake_on_connect=False), addr

    def handle_error(self, request, client_address):
        self.errors.append('handler')


class DAV(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    timeout = 4

    def log_message(self, *args):
        pass

    def respond(self, status, data=b'', **headers):
        self.send_response(status)
        self.send_header('Connection', 'close')
        self.send_header('Content-Length', str(len(data)))
        for name, value in headers.items():
            self.send_header(name.replace('_', '-'), value)
        self.end_headers()
        if self.command != 'HEAD':
            self.write_payload(data)

    def write_payload(self, data):
        self.wfile.write(data)

    def prop(self, path):
        audio = self.server.files.get(path)
        if audio:
            fields = (f'<d:resourcetype/><d:getcontentlength>{len(audio)}</d:getcontentlength>'
                      f'<d:getcontenttype>{self.server.mime}</d:getcontenttype><d:getetag>{self.server.tags[path]}</d:getetag>')
        else:
            fields = '<d:resourcetype><d:collection/></d:resourcetype>'
        return (f'<d:response><d:href>{path}</d:href><d:propstat><d:prop>{fields}'
                '<d:getlastmodified>Thu, 10 Dec 2026 12:00:00 GMT</d:getlastmodified></d:prop>'
                '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>')

    def drain(self):
        # rclone can send a PROPFIND body without knowing the XML length.
        encoding = self.headers.get('Transfer-Encoding')
        if encoding is None:
            size = int(self.headers.get('Content-Length', '0'))
            return 0 <= size <= 65536 and len(self.rfile.read(size)) == size
        if encoding.lower() != 'chunked' or 'Content-Length' in self.headers:
            return False
        remaining = 65536
        while True:
            size = int(self.rfile.readline(16), 16)
            if not 0 <= size <= remaining or len(self.rfile.read(size)) != size or self.rfile.read(2) != b'\r\n':
                return False
            if size == 0:
                return True
            remaining -= size

    def serve(self):
        origin = self.server
        origin.calls.append(self.command)
        if not hmac.compare_digest(self.headers.get('Authorization', ''), origin.auth):
            origin.errors.append('auth')
            return self.respond(401, WWW_Authenticate='Basic realm="Replay"')
        if not self.drain():
            origin.errors.append('body')
            return self.respond(400)
        path = self.path
        audio = origin.files.get(path)
        if self.command == 'PROPFIND':
            if audio:
                props = self.prop(path)
            elif path.rstrip('/') in ('', '/East', '/West'):
                directory = path.rstrip('/') + '/'
                props = self.prop(directory)
                if self.headers.get('Depth', '1') == '1':
                    if directory == '/':
                        props += self.prop('/East/') + self.prop('/West/')
                    else:
                        props += self.prop(directory + origin.filename)
            else:
                return self.respond(404)  # e.g. adjacent .lrc
            data = f'<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">{props}</d:multistatus>'.encode()
            return self.respond(207, data, Content_Type='application/xml; charset=utf-8')
        if not audio:
            return self.respond(404)
        headers = dict(ETag=origin.tags[path], Content_Type=origin.mime, Accept_Ranges='bytes')
        start, end = 0, len(audio) - 1
        status = 200
        if 'Range' in self.headers:
            match = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers['Range'])
            if not match:
                return self.respond(416, Content_Range=f'bytes */{len(audio)}')
            start = int(match[1])
            end = min(int(match[2] or end), end)
            if start > end:
                return self.respond(416, Content_Range=f'bytes */{len(audio)}')
            status = 206
            headers['Content_Range'] = f'bytes {start}-{end}/{len(audio)}'
        self.respond(status, audio[start:end + 1], **headers)
        if self.command == 'GET':
            origin.spans[path].append((start, end + 1, status, headers['ETag']))

    do_GET = do_HEAD = do_PROPFIND = serve


def launch_test(root, env, name, selector, checkpoint=report_checkpoint):
    device = env['DEVICE']
    result = root / (name + '.xcresult')
    print('Replay phase:', name, flush=True)
    variables = {**env, 'PHASE': name}
    if name in ('capture', 'baseline'):
        variables['AUTH_FILE'] = str(root / 'auth')
    launch = {k: v for k, v in os.environ.items() if not k.startswith(('TEST_RUNNER_', 'SIMCTL_CHILD_'))}
    launch.update({'TEST_RUNNER_WHARF_REPLAY_' + k: v for k, v in variables.items()})
    command('xcodebuild', 'test-without-building', '-project', 'Wharf.xcodeproj', '-scheme', 'Wharf',
            '-derivedDataPath', Path(os.environ['RUNNER_TEMP']) / 'WharfDD', '-destination', f'platform=iOS Simulator,id={device}',
            '-disableAutomaticPackageResolution', '-onlyUsePackageVersionsFromResolvedFile', '-skipPackageUpdates',
            '-parallel-testing-enabled', 'NO', '-collect-test-diagnostics', 'never', '-resultBundlePath', result,
            '-only-testing:WharfTests/' + selector, env=launch, checkpoint=checkpoint)
    summary = json.loads(command('xcrun', 'xcresulttool', 'get', 'test-results', 'summary', '--path', result))
    require(summary['passedTests'] == 1 and summary['failedTests'] == summary['skippedTests'] == 0, 'Test missing or skipped')
    home = Path(command(*SIM, 'get_app_container', device, 'ad.neko.wharf', 'data'))
    return json.loads((home / 'Library' / 'Caches' / f"Replay-{env['RUN']}-{name}.json").read_text())


def phase(root, env, name):
    report = launch_test(root, env, name, 'WebDAVReplayTests')
    require(report['phase'] == name and set(report['songs']) == {'East', 'West'}, 'Incomplete native report')
    if name != 'baseline':
        if TAGGED:
            require(all(s.get('id') for s in report['songs'].values()), 'Missing tagged recording')
        require(len({s['id'] for s in report['songs'].values()}) == 2, 'Duplicate recording')
    for folder, song in report['songs'].items():
        require(type(song['progress']) in (int, float) and .75 <= song['progress'] < math.inf, 'Unobserved player clock')
        if name != 'offline':
            require(all(type(song[k]) is int for k in ('requests', 'ranged', 'bytes')), 'Missing stream counters')
            if TAGGED:
                live = song['live']
                require(type(live['end']) in (int, float) and abs(live['end'] - 24) < .05 and
                        type(live['gapMS']) is int and live['gapMS'] >= 0, 'Incomplete playback observation')
        print(f"{folder}: {name} AV progress {song['progress']:.2f}s")
    return report


def offline(root, env, address, play=phase):
    # The HTTP server (including all handlers) is gone. A separate TCP tripwire
    # watches the old port continuously, serving no protocol, media, or TLS.
    with socket.socket() as wire:
        wire.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        wire.bind(address)
        wire.listen()
        ready, stop, clean = threading.Event(), threading.Event(), threading.Event()

        def watch():
            ready.set()
            while not stop.is_set():
                if select.select([wire], [], [], .1)[0]:
                    return
            clean.set()

        observer = threading.Thread(target=watch, daemon=True)
        observer.start()
        require(ready.wait(1), 'Provider detector did not start')
        try:
            report = play(root, env, 'offline')
        finally:
            stop.set()
            observer.join(1)
        require(clean.is_set() and not select.select([wire], [], [], .25)[0],
                'Provider connection attempted, or detector failed')
        # Positive control, only after the observation interval has ended.
        with socket.create_connection(address, timeout=1):
            require(select.select([wire], [], [], 1)[0], 'Provider detector unavailable')
        return report


def ordinary(root):
    return {'/East/Track.m4a': tone(root, 'East', 330, 12), '/West/Track.m4a': tone(root, 'West', 550, 17)}


@contextmanager
def fixture(root, device, nonce, files, handler=DAV):
    context = tls(root, device)
    password = secrets.token_hex(16)
    (root / 'auth').write_text(password)
    env = dict(DEVICE=device, RUN=nonce)
    if TAGGED:
        env['TAGGED'] = '1'
    if SHORT_CONTROL:
        env['SHORT_CONTROL'] = '1'
    with Origin((HOST, 0), handler) as server:
        server.filename, server.mime = ('Track.flac', 'audio/flac') if TAGGED else ('Track.m4a', 'audio/mp4')
        server.context = context
        address = server.server_address
        env['PORT'] = str(address[1])
        server.files = files
        server.tags, server.spans, server.calls, server.errors = {}, {}, [], []
        for path, payload in files.items():
            digest = hashlib.sha256(payload).hexdigest()
            server.tags[path] = '"' + digest + '"'
            env[path.split('/')[1].upper()] = digest
            server.spans[path] = []
        server.auth = 'Basic ' + base64.b64encode(('fixture:' + password).encode()).decode()
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield server, env
        finally:
            server.shutdown()
            worker.join()
            server.server_close()
            (root / 'auth').unlink()


def run(root, device, nonce, files, baseline):
    if SHORT_CONTROL:
        # Distinguish rejection after an interrupted range from failure on
        # clean streams small enough for one 32 KiB read. This is NOT a retry
        # or a substitute for the ordinary M4As, which remain a blocking test.
        print('Diagnostic only: two short AAC clips below 32 KiB', flush=True)
        files = {'/East/Track.m4a': tone(root, 'East', 330, 2), '/West/Track.m4a': tone(root, 'West', 550, 3)}
        require(all(0 < len(data) < 32768 for data in files.values()), 'Short control outside its size class')
    elif not TAGGED:
        files = ordinary(root)
    tagged_media = {}
    server = None
    try:
        with fixture(root, device, nonce, files) as (server, env):
            address = server.server_address
            captured = phase(root, env, 'baseline' if baseline else 'capture')
    finally:
        if server is not None:
            print(f'DAV requests={len(server.calls)} PROPFIND={server.calls.count("PROPFIND")} GET={server.calls.count("GET")} failures={len(server.errors)}', flush=True)
            for path, spans in server.spans.items():
                if TAGGED:
                    # Keep aggregate evidence even when Swift rejected a copy.
                    # MusicArtwork.flacPrefixArt reads one 256 KiB prefix in
                    # both legs. Include its cost, never its coverage.
                    prefix = (0, 256 << 10, 206, server.tags[path])
                    media = spans.copy()
                    if prefix in media:
                        media.remove(prefix)
                    tagged_media[path] = media
                    edge = covered = 0
                    for a, b, _, _ in sorted(media):
                        covered += max(0, b - max(a, edge))
                        edge = max(edge, b)
                    print(f"{path.split('/')[1]}: origin GETs={len(spans)} payload={sum(b - a for a, b, _, _ in spans)} "
                          f"artworkPrefix={len(spans) - len(media)} media206={sum(s == 206 for _, _, s, _ in media)} "
                          f"uncoveredBytes={len(files[path]) - covered}", flush=True)
                else:
                    print(f"{path.split('/')[1]}: served={sum(b - a for a, b, _, _ in spans)} bytes; "
                          f"first ranges (start, exclusive end, status)={[span[:3] for span in spans[:10]]}", flush=True)

    # A cancelled range can leave a handler error or mismatched byte counts.
    # Keep every check, but expose both tagged observations before rejecting.
    rejected = False

    def check(ok, reason):
        nonlocal rejected
        if not TAGGED:
            require(ok, reason)
        elif not ok:
            rejected = True
            print('Tagged accounting rejected:', reason, flush=True)

    require(not any(error != 'handler' for error in server.errors) and server.calls.count('PROPFIND') >= 2,
            'Incomplete authenticated DAV observations')
    check(not server.errors, 'Incomplete authenticated DAV observations')
    measurements = {}
    for path, spans in server.spans.items():
        folder = path.split('/')[1]
        song = captured['songs'][folder]
        if TAGGED:
            measurements[folder] = dict(end=song['live']['end'], advance=song['progress'],
                                        maxAdvanceGapMs=song['live']['gapMS'], GETs=len(spans),
                                        payload=sum(b - a for a, b, _, _ in spans), streamRequests=song['requests'])
            print(f"{folder}: live {measurements[folder]}", flush=True)
            check(len(tagged_media[path]) == len(spans) - 1, 'Missing ordinary FLAC artwork range')
            spans = tagged_media[path]
        edge = count = ranges = unique = 0
        tags = {span[3] for span in spans}
        check(tags == {server.tags[path]}, 'Missing or changing ETag')
        for start, end, status, _ in sorted(spans):
            check(start <= edge, 'Gap in served media')
            unique += max(0, end - max(start, edge))
            edge = max(edge, end)
            count += end - start
            ranges += status == 206
        kind = 'origin excluding artwork prefix' if TAGGED else 'origin'
        print(f"{folder}: {kind} GETs={len(spans)} 206={ranges} payload={count} unique={unique} strongETags={len(tags)}; "
              f"stream requests={song['requests']} ranged={song['ranged']} bytes={song['bytes']}", flush=True)
        check(edge == len(files[path]) and ranges and count == song['bytes'] and len(spans) <= song['requests'],
              'Missing coverage, ranges or unexplained provider bytes')

    if rejected:
        raise TaggedAccountingFailure('Rejected tagged origin accounting')
    if baseline:
        return measurements
    replayed = offline(root, env, address)
    require(captured['pid'] != replayed['pid'], 'Same host process')
    for folder in captured['songs']:
        require(captured['songs'][folder]['id'] == replayed['songs'][folder]['id'], 'Changed recording ID')
    print('Offline: distinct process, origin stopped, 0 provider TCP connections, 0 provider payload bytes')
    return measurements


def fresh(temp, files=None, baseline=False, *, perform=run):
    model, runtime = DESTINATIONS[os.getenv('DESTINATION', 'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.2')]
    nonce = str(uuid.uuid4())
    with tempfile.TemporaryDirectory(prefix='wharf-replay-', dir=temp) as root:
        device = command(*SIM, 'create', 'Replay-' + nonce, 'com.apple.CoreSimulator.SimDeviceType.' + model,
                         'com.apple.CoreSimulator.SimRuntime.iOS-' + runtime)
        uuid.UUID(device)
        try:
            print('Preparing disposable simulator', flush=True)
            command(*SIM, 'bootstatus', device, '-b')
            print('Simulator booted; creating local media and disposable TLS identity', flush=True)
            return perform(Path(root), device, nonce, files, baseline)
        finally:
            for action in ['shutdown', 'delete']:
                try:
                    subprocess.run([*SIM, action, device], timeout=10, check=action == 'delete',
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                except subprocess.TimeoutExpired:
                    if action == 'delete':
                        raise


def runner_temp():
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    require(Path.cwd() not in (temp, *temp.parents), 'Runner temp must be outside checkout')
    return temp


def main():
    require(not sys.argv[1:] or TAGGED or SHORT_CONTROL, 'Unexpected replay arguments')
    temp = runner_temp()
    if not TAGGED:
        return fresh(temp)

    with tempfile.TemporaryDirectory(prefix='wharf-songs-', dir=temp) as root:
        files = {
            '/East/Track.flac': tagged_flac(Path(root), 'East', 'First Light', 'Reed Trio',
                                           [62, 66, 69, 71, 69, 66, 64, 62, 67, 71, 74, 69, 66, 64, 61, 62]),
            '/West/Track.flac': tagged_flac(Path(root), 'West', 'Last Ferry', 'Cove Duo',
                                           [69, 67, 64, 60, 65, 64, 62, 59, 60, 64, 67, 65, 64, 62, 59, 57]),
        }
    print('Tagged FLAC: cold install, cache off', flush=True)
    try:
        off = fresh(temp, files, baseline=True)
    except TaggedAccountingFailure:
        off = None
        print('Tagged FLAC: cache-off accounting FAILED; collecting independent cache-on evidence', flush=True)
    print('Tagged FLAC: cold install, cache on (up to 10s after EOF per pending commit)', flush=True)
    on = fresh(temp, files)
    print('Offline: tagged titles, artists, durations and recording identities verified')
    require(off is not None, 'Tagged FLAC cache-off accounting failed')
    # Seek-free playback to natural EOF on both installs. Compare only exact
    # AV windows; gaps are sampled observation intervals, not audio loss.
    if all(off[f][key] == on[f][key] for f in off for key in ('end', 'advance')):
        for folder in off:
            delta = {key: on[folder][key] - off[folder][key]
                     for key in ('GETs', 'payload', 'streamRequests', 'maxAdvanceGapMs')}
            print(f'{folder}: observed cache-on minus cache-off {delta}')
    else:
        print('Unequal sampled AV windows: measurements only')


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    main()
