"""Opt-in follow-up only: python3 -I -B .github/scripts/wifi-tagged.py --after-wifi-pair"""
import array
import importlib.util
import math
from pathlib import Path
import random
import re
import signal
import struct
import sys
import threading
import time
import wave


def boxes(data):
    pos = 0
    while pos < len(data):
        size, kind = struct.unpack_from('>I4s', data, pos)
        header = 8
        if size == 1:
            size, = struct.unpack_from('>Q', data, pos + 8)
            header = 16
        elif size == 0:
            size = len(data) - pos
        replay.require(header <= size <= len(data) - pos, 'Invalid box')
        yield kind, data[pos:pos + size], data[pos + header:pos + size]
        pos += size


def child(data, name):
    result, = (body for kind, _, body in boxes(data) if kind == name)
    return result


def box(kind, body):
    return struct.pack('>I4s', 8 + len(body), kind) + body


def tagged(raw):
    # Count encoded AAC packets, not container overhead, free space or tags.
    moov = child(raw, b'moov')
    table = moov
    for name in (b'trak', b'mdia', b'minf', b'stbl'):
        table = child(table, name)
    sizes = child(table, b'stsz')
    fixed, count = struct.unpack_from('>II', sizes, 4)
    audio = fixed * count if fixed else sum(struct.unpack(f'>{count}I', sizes[12:]))
    replay.require(child(table, b'stsd')[12:16] == b'mp4a' and (1 << 20) < audio <= len(child(raw, b'mdat')),
                   'Short or invalid AAC')

    def field(kind, value):
        return box(kind, box(b'data', struct.pack('>II', 1, 0) + value))

    fields = field(b'\xa9nam', b'Solar Arch') + field(b'\xa9ART', b'Glass Bay')
    handler = box(b'hdlr', bytes(8) + b'mdirappl' + bytes(9))
    tags = box(b'udta', box(b'meta', bytes(4) + handler + box(b'ilst', fields)))
    movie = box(b'moov', b''.join(atom for kind, atom, _ in boxes(moov) if kind != b'udta') + tags)
    # Keep every media chunk at its original offset. If afconvert put the
    # index first, retire that box in place and append the tagged index.
    payload = bytearray()
    for kind, atom, _ in boxes(raw):
        if kind == b'moov':
            if len(payload) + len(atom) < len(raw):
                payload += box(b'free', bytes(len(atom) - 8))
        else:
            if atom[:4] == bytes(4):
                atom = struct.pack('>I', len(atom)) + atom[4:]
            payload += atom
    print(f'Tagged M4A: AAC bytes={audio} samples={count}', flush=True)
    return bytes(payload) + movie


def song(root):
    # 104 s of synthetic plucks, bass and brushed percussion, no input media.
    rate = 48000
    brush = random.Random(6596)
    phrase = array.array('h')
    for note in (57, 64, 67, 71, 69, 64, 67, 62, 60, 67, 71, 74, 72, 67, 62, 59):
        hz = 440 * 2 ** ((note - 69) / 12)
        for i in range(rate // 2):
            t = i / rate
            phase = math.tau * hz * t
            level = min(1, t * 100) * (1 - 2 * t)
            pluck = 8000 * math.sin(phase) + 2200 * math.sin(3 * phase)
            phrase.append(int(level * (pluck + brush.uniform(-640, 640))))
            phrase.append(int(level * (6000 * math.sin(phase / 2) + .4 * pluck + brush.uniform(-640, 640))))
    with wave.open(str(root / 'song.wav'), 'wb') as source:
        source.setparams((2, 2, rate, 0, 'NONE', ''))
        source.writeframes(phrase.tobytes() * 13)
    replay.command('/usr/bin/afconvert', '-f', 'm4af', '-d', 'aac', '-b', '96000', '-s', '0',
                   root / 'song.wav', root / 'song.m4a')
    return tagged((root / 'song.m4a').read_bytes())


def play(root, env, phase):
    def diagnostic(output):
        wifi.diagnostics(output, {})
        for code in re.findall(rb'WHARF_TAGGED_FAILURE ([a-z]{1,20})\b', output)[:2]:
            if code in wifi.FAILURES or code == b'refill':
                print('Tagged M4A: failed check', code.decode(), flush=True)
    try:
        report = replay.launch_test(root, env, phase, 'WiFiTaggedSongTests/play()', diagnostic)
    finally:
        if phase == 'capture':
            try:
                wifi.eligibility(env, {})
            except Exception:
                print('Tagged M4A: timing unavailable', flush=True)
    replay.require(report['phase'] == phase and report['id'] and type(report['pid']) is int and report['pid'] > 0 and
                   report['source'] in (('refill', 'passive') if phase == 'capture' else ('offline',)) and
                   0.75 <= report['progress'] < 105 and
                   type(report['gapMS']) is int and 0 <= report['gapMS'] <= 1000, 'Missing playback')
    print(f"Tagged M4A: AV progressMs={int(1000 * report['progress'])} maxGapMs={report['gapMS']}", flush=True)
    return report


def verify(server, live, size):
    reads = server.reads
    media = [r for r in reads if r.purpose == 'media']
    extras = [r for r in reads if r.purpose == 'extra']
    refill = live['source'] == 'refill'
    replay.require(len(extras) == int(refill), 'Unexpected conditional request count')
    # Account for every GET, including interrupted bodies. A second whole
    # download, a hidden probe, or unexplained writes cannot pass as playback.
    replay.require(not server.errors and len(server.calls) == len(reads) and
                   server.calls.count('GET') == len(media) + len(extras) and
                   server.calls.count('PROPFIND') == len(reads) - len(media) - len(extras) and
                   any(r.purpose == 'prop' and r.status == 207 for r in reads) and
                   all(r.at >= live['start'] for r in reads), 'Unverified DAV operation')
    # Bytes already accepted by TLS can still be in flight when a range
    # is abandoned. Never debit completed responses or the new GET for them.
    outstanding = sum(r.sent for r in media) - live['bytes']
    replay.require(abs(live['end'] - 104) < .1 and live['progress'] >= 102.9 and
                   0 < sum(r.status == 206 for r in media) <= live['ranged'] <= live['requests'] and
                   len(media) <= live['requests'] and
                   all(r.versioned and r.status in (200, 206) and 0 < r.sent <= r.expected <= size and
                       (r.sent == r.expected or r.interrupted) for r in media) and live['bytes'] > (1 << 20) and
                   0 <= outstanding <= sum(r.sent - 1 for r in media if r.interrupted), 'Unexplained player reads')
    if not refill:
        # Passive is an independent result, not proof of a Wi-Fi transfer.
        boundary = 0
        for read in sorted(media, key=lambda r: r.offset):
            replay.require(read.offset <= boundary and read.sent == read.expected and not read.interrupted,
                           'Incomplete passive coverage')
            boundary = max(boundary, read.offset + read.sent)
        replay.require(boundary == size and outstanding == 0, 'Unverified passive capture')
        print('Tagged M4A: passive only, extra bytes=0; Wi-Fi refill unproven', flush=True)
        return
    extra, = extras
    replay.require(extra.matched and extra.versioned and extra.notified and extra.status == 200 and
                   extra.sent == extra.expected == size and
                   any(r.status == 206 and 0 < r.interrupted < extra.at and r.sent < r.expected for r in media) and
                   live['playing'] + 3 <= extra.at <= live['until'], 'Unproved interrupted refill')
    earlier_request_bytes = sum(r.sent for r in media if r.at < extra.at)
    print(f'Tagged M4A: final bytes for media requests started before refill={earlier_request_bytes} '
          f'abandoned writes={outstanding} '
          f'whole If-Match GETs=1 extra bytes={size} afterMs={int((extra.at - live["playing"]) * 1000)}', flush=True)


def run(root, device, nonce, _files, _baseline):
    audio = song(root)
    files = {'/East/Track.m4a': audio}
    server = None
    start = time.time()
    try:
        with replay.fixture(root, device, nonce, files, wifi.MeasuredDAV) as (server, env):
            server.reads, server.lock, server.claimed = [], threading.Lock(), set()
            env.update(WIFI_TAGGED='1', EAST_SIZE=str(len(audio)))
            live = play(root, env, 'capture')
    finally:
        if server is not None:
            wifi.account(server, {'onEast': start})  # includes failed attempts after handler shutdown
    verify(server, live, len(audio))
    local = replay.offline(root, env, server.server_address, play=play)
    replay.require(live['pid'] != local['pid'] and live['id'] == local['id'] and local['bytes'] == len(audio),
                   'Changed recording or same host')
    print(f"Tagged M4A: source={live['source']} verifiedBytes={local['bytes']} tags and SHA256 matched, "
          'fresh process, offline provider connections=0 bytes=0', flush=True)


if __name__ == '__main__':
    if sys.argv[1:] != ['--after-wifi-pair'] or not sys.flags.isolated or not sys.dont_write_bytecode:
        sys.exit('Requires isolated opt-in after ordinary Wi-Fi pair')
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    try:
        # The ordinary runner loads its own adjacent replay.py by file path.
        spec = importlib.util.spec_from_file_location('wifi_replay', Path(__file__).resolve().with_name('wifi-replay.py'))
        wifi = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = wifi
        spec.loader.exec_module(wifi)
        replay = wifi.replay
        replay.DEADLINE = time.monotonic() + 30 * 60
        replay.fresh(replay.runner_temp(), perform=run)
    except Exception:
        sys.exit('Tagged M4A proof failed')
