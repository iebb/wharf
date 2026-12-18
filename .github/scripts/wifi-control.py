"""One real native receive on disposable HTTPS loopback, independent of playback and replay."""
import importlib.util
from pathlib import Path
import re
import signal
import sys
import threading
import time
from types import SimpleNamespace

# -I omits cwd. Register the sibling before execution for its dataclass.
spec = importlib.util.spec_from_file_location('wifi_replay', Path(__file__).resolve().with_name('wifi-replay.py'))
wifi = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = wifi
spec.loader.exec_module(wifi)
replay = wifi.replay
TRACK = '/East/Track.m4a'
FAILURES = set(b'''environment credentials fixture route stage descriptor transfer validation readback cache operation'''.split())


class ControlDAV(wifi.MeasuredDAV):
    # Keep the measured payload, authentication, conditional checks and TLS
    # close_notify. Omit generated Server/Date so Swift can compare the raw
    # response head byte for byte, not just a few parsed fields.
    send_response = replay.DAV.send_response_only
    rbufsize = 0  # Don't read past the end of the single request.

    def handle(self):
        with self.server.lock:
            self.server.connections += 1  # Also count a connection lost before HTTP.
        super().handle()

    def serve(self):
        if (self.raw_requestline != b'GET /East/Track.m4a HTTP/1.1\r\n' or
                list(self.headers) != ['Host', 'Authorization', 'Accept-Encoding', 'If-Match', 'Connection'] or
                self.headers.get_all('Accept-Encoding') != ['identity'] or self.connection.pending()):
            self.server.errors.append('request')
            self.close_connection = True
            return
        super().serve()

    do_GET = do_HEAD = do_PROPFIND = serve


def diagnostics(output):
    # Include every stage in the simulator wire allowlist, including a partial
    # trace on timeout. Never forward raw tool output or wall-clock timestamps.
    start = None
    for code, timestamp in re.findall(rb'\bWHARF_WIFI_WIRE ([a-zA-Z0-9]{1,32})\b(?: (\d{13})\b)?', output):
        if code not in wifi.WIRE:
            continue
        stamp = int(timestamp or 0)
        if start is None:
            start = stamp
        elapsed = f'+{stamp - start}ms' if start and 0 <= stamp - start <= 60000 else 'untimed'
        print('Control WHARF_WIFI_WIRE', code.decode(), elapsed, flush=True)
    if start is None:
        print('Control: no wire stage observed', flush=True)
    for code in re.findall(rb'\bWHARF_CONTROL_FAILURE ([a-z]{1,24})\b', output):
        if code in FAILURES:
            print('Control native failure:', code.decode(), flush=True)


def launch(root, env):
    # replay.command checkpoints both streams on failures/timeouts only. Tap
    # both on success as well, before checking the xcresult and native report.
    tools = replay.subprocess

    def observed(args, **kwargs):
        result = tools.run(args, **kwargs)
        if args[:2] == ('xcodebuild', 'test-without-building') and not result.returncode:
            diagnostics(result.stdout + result.stderr)
        return result

    replay.subprocess = SimpleNamespace(run=observed, TimeoutExpired=tools.TimeoutExpired)
    try:
        return replay.launch_test(root, env, 'control', 'WiFiTransferControlTests/wholeResponse()', checkpoint=diagnostics)
    finally:
        replay.subprocess = tools


def run(root, device, nonce, _files, _baseline):
    # afconvert leaves the same original East.m4a beside the disposable auth
    # file for independent byte-by-byte validation inside the simulator test.
    data = replay.tone(root, 'East', 330, 12)
    size = len(data)
    replay.require(65536 < size <= 1 << 20, 'Media class')
    server = None
    try:
        with replay.fixture(root, device, nonce, {TRACK: data}, ControlDAV) as (server, env):
            server.reads, server.lock, server.claimed = [], threading.Lock(), set()
            server.connections = 0
            env.update(WIFI_CONTROL='1', AUTH_FILE=str(root / 'auth'), EAST_SIZE=str(size))
            report = launch(root, env)
    finally:
        # fixture joins all handlers before we trust any counters.
        if server is not None:
            reads = server.reads
            print(f'Control sockets={server.connections} requests={len(reads)} errors={len(server.errors)} '
                  f'IfMatch={sum(r.matched for r in reads)} written={sum(r.sent for r in reads)} expected={size} '
                  f'closeNotify={sum(r.notified for r in reads)}', flush=True)
    replay.require(not server.errors and server.connections == len(reads) == 1 and server.calls == ['GET'] and
                   server.claimed == {TRACK} and server.spans[TRACK] == [(0, size, 200, server.tags[TRACK])],
                   'Origin accounting')
    read, = reads
    replay.require(read.path == TRACK and read.purpose == 'extra' and read.matched and read.versioned and
                   read.status == 200 and read.expected == read.sent == size and not read.interrupted and read.notified,
                   'Incomplete conditional response')
    replay.require(report['valid'] is True and all(type(report[k]) is int for k in
                   ('headers', 'chunks', 'validated', 'reported')) and report['headers'] == 1 and
                   1 < report['chunks'] <= size and report['validated'] == report['reported'] == size,
                   'Incomplete native evidence')
    print(f'Control: 1 authenticated whole If-Match GET; validated={size} readback={size} '
          'SHA256 verified, clean TLS EOF, descriptor closed, no offline entry', flush=True)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    # Cold simulator setup only; receive retains its native 20-second idle watchdog.
    replay.DEADLINE = time.monotonic() + 27 * 60
    try:
        replay.require(not sys.argv[1:], 'Unexpected argument')
        replay.fresh(replay.runner_temp(), perform=run)
    except Exception as error:
        known = ('Replay deadline reached', 'Test missing or skipped', 'Media class', 'Origin accounting',
                 'Incomplete conditional response', 'Incomplete native evidence')
        reason = next((text for text in known if error.args == (text,)), 'Wi-Fi transfer control failed')
        raise SystemExit(reason) from None
