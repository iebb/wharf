"""Disposable, runner-local WebDAV proof. Never write media, keys or results to the checkout."""
import array
import base64
import hashlib
import hmac
import http.server
import json
import math
import os
from pathlib import Path
import re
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
DEADLINE = time.monotonic() + 15 * 60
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


def report_checkpoint(output):
    # More than one observer may report a state before the test assertion.
    # Keep the order so an earlier rejection is not hidden by the final check.
    steps = re.findall(rb'WHARF_REPLAY_STEP ([a-z]{1,36})\b', output)
    print('Replay checkpoints:', ' '.join(s.decode() for s in steps[:64]), flush=True)
    print('Last observed test step:', steps[-1].decode() if steps else 'no test marker', flush=True)
    counters = re.findall(rb'WHARF_REPLAY_COUNTS (\d{1,12}) (\d{1,12}) (\d{1,12})\b', output)
    for req, ranged, received in counters[:2]:
        print(f'Observed stream requests={int(req)} ranged={int(ranged)} bytes={int(received)}', flush=True)


def command(*args, **kwargs):
    # No command takes a private key value, password or authorization header as an argument.
    remaining = DEADLINE - time.monotonic()
    require(remaining > 0, 'Replay deadline reached')
    # Print only our allowlisted test markers, never a raw command, key,
    # HTTP header, launch environment, Xcode output or result bundle.
    try:
        result = subprocess.run(args, capture_output=True, timeout=remaining, **kwargs)
    except subprocess.TimeoutExpired as exc:
        report_checkpoint((exc.stdout or b'') + (exc.stderr or b''))
        raise RuntimeError(f'{Path(args[0]).name} {args[1]} reached replay deadline') from None
    if result.returncode:
        report_checkpoint(result.stdout + result.stderr)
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
            self.wfile.write(data)

    def prop(self, path):
        audio = self.server.files.get(path)
        if audio:
            fields = (f'<d:resourcetype/><d:getcontentlength>{len(audio)}</d:getcontentlength>'
                      f'<d:getcontenttype>audio/mp4</d:getcontenttype><d:getetag>{self.server.tags[path]}</d:getetag>')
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
                        props += self.prop(directory + 'Track.m4a')
            else:
                return self.respond(404)  # e.g. adjacent .lrc
            data = f'<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">{props}</d:multistatus>'.encode()
            return self.respond(207, data, Content_Type='application/xml; charset=utf-8')
        if not audio:
            return self.respond(404)
        headers = dict(ETag=origin.tags[path], Content_Type='audio/mp4', Accept_Ranges='bytes')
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


def phase(root, env, name):
    device = env['DEVICE']
    result = root / (name + '.xcresult')
    print('Replay phase:', name, flush=True)
    variables = {**env, 'PHASE': name}
    if name == 'capture':
        variables['AUTH_FILE'] = str(root / 'auth')
    launch = {k: v for k, v in os.environ.items() if not k.startswith(('TEST_RUNNER_', 'SIMCTL_CHILD_'))}
    launch.update({'TEST_RUNNER_WHARF_REPLAY_' + k: v for k, v in variables.items()})
    command('xcodebuild', 'test-without-building', '-project', 'Wharf.xcodeproj', '-scheme', 'Wharf',
            '-derivedDataPath', Path(os.environ['RUNNER_TEMP']) / 'WharfDD', '-destination', f'platform=iOS Simulator,id={device}',
            '-disableAutomaticPackageResolution', '-onlyUsePackageVersionsFromResolvedFile', '-skipPackageUpdates',
            '-parallel-testing-enabled', 'NO', '-collect-test-diagnostics', 'never', '-resultBundlePath', result,
            '-only-testing:WharfTests/WebDAVReplayTests', env=launch)
    summary = json.loads(command('xcrun', 'xcresulttool', 'get', 'test-results', 'summary', '--path', result))
    require(summary['passedTests'] == 1 and summary['failedTests'] == summary['skippedTests'] == 0, 'Test missing or skipped')
    home = Path(command(*SIM, 'get_app_container', device, 'ad.neko.wharf', 'data'))
    report = json.loads((home / 'Library' / 'Caches' / f"Replay-{env['RUN']}-{name}.json").read_text())
    require(report['phase'] == name and set(report['songs']) == {'East', 'West'}, 'Incomplete native report')
    require(len({s['id'] for s in report['songs'].values()}) == 2, 'Duplicate recording')
    for folder, song in report['songs'].items():
        require(song['progress'] >= .75, 'Unobserved player clock')
        print(f"{folder}: {name} AV progress {song['progress']:.2f}s")
    return report


def offline(root, env, address):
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
            report = phase(root, env, 'offline')
        finally:
            stop.set()
            observer.join(1)
        require(clean.is_set() and not select.select([wire], [], [], .25)[0],
                'Provider connection attempted, or detector failed')
        # Positive control, only after the observation interval has ended.
        with socket.create_connection(address, timeout=1):
            require(select.select([wire], [], [], 1)[0], 'Provider detector unavailable')
        return report


def run(root, device, nonce):
    files = {'/East/Track.m4a': tone(root, 'East', 330, 12), '/West/Track.m4a': tone(root, 'West', 550, 17)}
    context = tls(root, device)
    password = secrets.token_hex(16)
    (root / 'auth').write_text(password)
    env = dict(DEVICE=device, RUN=nonce)
    with Origin((HOST, 0), DAV) as server:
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
            captured = phase(root, env, 'capture')
        finally:
            server.shutdown()
            worker.join()
            server.server_close()
            (root / 'auth').unlink()
            print(f'DAV requests={len(server.calls)} PROPFIND={server.calls.count("PROPFIND")} GET={server.calls.count("GET")} failures={len(server.errors)}', flush=True)
            for path, spans in server.spans.items():
                print(f"{path.split('/')[1]}: served={sum(b - a for a, b, _, _ in spans)} bytes; "
                      f"first ranges (start, exclusive end, status)={[span[:3] for span in spans[:10]]}", flush=True)
    require(not server.errors and server.calls.count('PROPFIND') >= 2, 'Incomplete authenticated DAV observations')
    for path, spans in server.spans.items():
        folder = path.split('/')[1]
        edge = count = ranges = 0
        tags = {span[3] for span in spans}
        require(tags == {server.tags[path]}, 'Missing or changing ETag')
        for start, end, status, _ in sorted(spans):
            require(start <= edge, 'Gap in served media')
            edge = max(edge, end)
            count += end - start
            ranges += status == 206
        song = captured['songs'][folder]
        print(f"{folder}: origin GETs={len(spans)} 206={ranges} payload={count} unique={edge} strongETags={len(tags)}; "
              f"stream requests={song['requests']} ranged={song['ranged']} bytes={song['bytes']}", flush=True)
        require(edge == len(files[path]) and ranges and count == song['bytes'] and len(spans) <= song['requests'],
                'Missing coverage, ranges or unexplained provider bytes')

    replayed = offline(root, env, address)
    require(captured['pid'] != replayed['pid'], 'Same host process')
    for folder in captured['songs']:
        require(captured['songs'][folder]['id'] == replayed['songs'][folder]['id'], 'Changed recording ID')
    print('Offline: distinct process, origin stopped, 0 provider TCP connections, 0 provider payload bytes')


def main():
    model, runtime = DESTINATIONS[os.getenv('DESTINATION', 'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.2')]
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    require(Path.cwd() not in (temp, *temp.parents), 'Runner temp must be outside checkout')
    nonce = str(uuid.uuid4())
    with tempfile.TemporaryDirectory(prefix='wharf-replay-', dir=temp) as root:
        device = command(*SIM, 'create', 'Replay-' + nonce, 'com.apple.CoreSimulator.SimDeviceType.' + model,
                         'com.apple.CoreSimulator.SimRuntime.iOS-' + runtime)
        uuid.UUID(device)
        try:
            print('Preparing disposable simulator', flush=True)
            command(*SIM, 'bootstatus', device, '-b')
            print('Simulator booted; creating local media and disposable TLS identity', flush=True)
            run(Path(root), device, nonce)
        finally:
            for action in ['shutdown', 'delete']:
                try:
                    subprocess.run([*SIM, action, device], timeout=10, check=action == 'delete',
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                except subprocess.TimeoutExpired:
                    if action == 'delete':
                        raise


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    main()
