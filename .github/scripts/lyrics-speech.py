"""Private, disposable 24 kHz speech input. No model, remote voice, song or lyric cues."""
from array import array
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import wave


RATE = 24_000
LINES = ('Blue boats cross the bay.', 'Wait for the green light.',
         'Blue boats cross the bay.', 'Then take the last train home.')


def render(folder):
    # The preinstalled compact voice only. Do not fetch a voice or fall back to a service.
    listed = subprocess.check_output(['/usr/bin/say', '-v', '?'], stderr=subprocess.DEVNULL, timeout=15)
    if not any(row.split()[:1] == [b'Samantha'] and b'en_US' in row.partition(b'#')[0].split() for row in listed.splitlines()):
        raise SystemExit('Required local voice unavailable')
    clips = {}
    pcm = array('h')
    starts = []
    for i, (phrase, gap) in enumerate(zip(LINES, (0.45, 0.95, 2.25, 0.80))):
        if phrase not in clips:
            path = folder / f'{i}.wav'
            subprocess.run(['/usr/bin/say', '-v', 'Samantha', '-r', '165', '--file-format=WAVE',
                            '--data-format=LEI16@24000', '-o', str(path), phrase], check=True, timeout=30,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            with wave.open(str(path), 'rb') as sound:
                if ((sound.getnchannels(), sound.getsampwidth(), sound.getframerate(), sound.getcomptype())
                        != (1, 2, RATE, 'NONE') or not RATE // 2 <= sound.getnframes() <= RATE * 6):
                    raise SystemExit('Unexpected local speech format')
                samples = array('h', sound.readframes(sound.getnframes()))
            active = [j for j, value in enumerate(samples) if abs(value) > 327]
            if not active or active[-1] - active[0] < RATE // 2:
                raise SystemExit('Incomplete local speech')
            offset = min(300, active[0])
            clips[phrase] = samples[active[0] - offset:active[-1] + 500], offset
        clip, offset = clips[phrase]
        pcm.extend(array('h', [0]) * round(RATE * gap))
        starts.append((len(pcm) + offset) / RATE)
        pcm.extend(clip)
    pcm.extend(array('h', [0]) * RATE)
    stereo = array('h', [0]) * (2 * len(pcm))
    stereo[::2] = pcm
    stereo[1::2] = array('h', (round(0.93 * value) for value in pcm))
    return stereo, {'starts': starts, 'duration': len(pcm) / RATE}


@contextmanager
def speech(temp):
    # Called only after focused-checks' second exact gate. Xcode auto-includes
    # the temporary resource in the Debug app; it is never a sidecar or a cue.
    if sys.platform != 'darwin' or sys.byteorder != 'little' or os.getenv('GITHUB_ACTIONS') != 'true':
        raise SystemExit('Expected a hosted Mac')
    output = Path('Wharf/WharfQASpeech.wav')
    truth = Path('Wharf/WharfQAReference.json')
    if any(path.exists() or path.is_symlink() or path.resolve() != path.absolute() for path in (output, truth)):
        raise SystemExit('Expected a clean speech destination')
    try:
        with TemporaryDirectory(dir=temp) as directory:
            stereo, expected = render(Path(directory))
            with wave.open(str(output), 'wb') as audio:
                audio.setparams((2, 2, RATE, 0, 'NONE', 'not compressed'))
                audio.writeframes(stereo.tobytes())
            # Test oracle only. The coordinator, player and model never receive
            # these numbers. The only lyrics input is four lines of plain text.
            truth.write_text(json.dumps(expected))
        yield
    finally:
        output.unlink(missing_ok=True)
        truth.unlink(missing_ok=True)
