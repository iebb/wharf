"""Only emit fixed process and termination categories. No device data or raw reports."""
import json
from pathlib import Path
import sys

work, device, attachments = sys.argv[1:]
work = Path(work)
start = (work / 'wharf-rotation-start').stat().st_mtime
log = (work / 'wharf-rotation.log').read_text(errors='replace')
restarted = 'Restarting after unexpected exit' in log
passed = "testDarkRotationThenSecondVideo]' passed" in log
for marker, label in [('WharfMedia-dark-tablet-movie', 'landscape playback'),
                      ('WharfMedia-dark-tablet-after-done', 'landscape folder'),
                      ('WharfMedia-dark-tablet-portrait-folder', 'portrait folder'),
                      ('WharfMedia-dark-tablet-portrait-movie', 'second movie'),
                      ('WharfMedia-dark-tablet-portrait-done', 'portrait folder after Done')]:
    if marker in log:
        print('iPad reached:', label)

# Xcode may retain a test-generated incident as an attachment rather than
# leaving the original in DiagnosticReports. These directories stay local.
home = Path.home() / 'Library'
roots = [home / 'Logs/DiagnosticReports',
         home / 'Developer/CoreSimulator/Devices' / device / 'data/Library/Logs/CrashReporter',
         Path(attachments)]
processes = {'Wharf', 'HomeShareCaptures-Runner', 'testmanagerd', 'xctest', 'SpringBoard'}
signals = {'SIGKILL', 'SIGSEGV', 'SIGBUS', 'SIGILL', 'SIGABRT', 'SIGTRAP', 'SIGFPE', 'SIGTERM'}
types = {'EXC_BAD_ACCESS', 'EXC_BAD_INSTRUCTION', 'EXC_BREAKPOINT', 'EXC_CRASH', 'EXC_RESOURCE', 'EXC_GUARD'}
results = set()
for root in roots:
    for report in root.glob('*.ips'):
        try:
            if report.is_symlink() or report.stat().st_mtime < start or report.stat().st_size > 40_000_000:
                continue
            raw = report.read_text(errors='replace').strip()
            header, end = json.JSONDecoder().raw_decode(raw)
            body = json.loads(raw[end:]) if raw[end:].strip() else header
            process = body.get('procName', header.get('app_name'))
            if process not in processes:
                continue
            exc = body.get('exception') or {}
            term = body.get('termination') or {}
            reason = [v for v, options in ((exc.get('type'), types), (exc.get('signal'), signals)) if v in options]
            if term.get('code') in (0x8badf00d, '0x8badf00d'):
                reason.append('watchdog timeout')
            elif term.get('namespace') in {'JETSAM', 'WATCHDOG', 'DYLD', 'CODESIGNING'}:
                reason.append(term['namespace'])
            results.add((process, ' / '.join(reason) or 'unknown'))
        except (ValueError, OSError, KeyError, AttributeError, TypeError):
            continue
for process, reason in sorted(results):
    print('Stopped process:', process, 'reason:', reason)
if restarted:
    print('Runner restarted; no pass')
    if not results:
        print('Stopped process: unknown; reason: unknown')
if restarted or not passed or results:
    raise SystemExit(1)
print('Both movies completed the check in one test with no runner restart')
