#!/usr/bin/env python3
"""Collect actual licence texts from resolved SwiftPM checkouts on the Builder."""
from pathlib import Path
import json
root = Path(__file__).resolve().parents[1]
checkouts = root / '.build/checkouts'
pins = json.loads((root / 'Package.resolved').read_text())['pins']
parts = ['# WharfTelegram third-party notices\n\n'
    'WharfTelegram reuses transport, session, SRP and mapping patterns from '
    'Telisten origin/master (78b7506), copyright 2026 Kitta Ltd. '
    'The app must reproduce these notices in its third-party acknowledgments.\n\n'
    'The Telegram API schema is pinned to layer 225 in Schema/; the generated '
    'client is emitted by UInt8Co/swift-mtproto 1.0.0. '
    'HPRTMP and Telegram CDN code are not used.\n\n'
    'Only TLCoding, MTProtoBaseSchema, MTProtoCrypto, MTProtoClientKit and '
    'NIOMTProtoEncryption products are requested. SwiftSyntax macro support, '
    'Swift Argument Parser and Swift System may be resolved as build tools.\n\n',
    '## Telisten — BSD 3-Clause\n\n```text\n' + (root / 'LICENSE-Telisten').read_text() + '\n```\n']
for pin in sorted(pins, key=lambda x: x['identity']):
    name = pin['identity']
    state = pin['state']
    parts.append(f"\n## {name} — {state.get('version', state.get('revision'))}\n\n"
                 f"Source: {pin.get('location', '')}\n\nRevision: `{state['revision']}`\n")
    repo = checkouts / name
    # Include both the package licence and bundled dependencies' copyright
    # notices (notably BoringSSL), not merely an SPDX label or URL.
    files = sorted(x for x in repo.rglob('*') if x.is_file() and
        (x.name.upper().startswith(('LICENSE', 'LICENCE', 'COPYING', 'NOTICE')))
        and '.git' not in x.parts)
    if not files:
        raise SystemExit(f'Missing licence text for {name}')
    for file in files:
        parts.append(f"\n### {file.relative_to(repo)}\n\n```text\n" + file.read_text(errors='replace') + '\n```\n')
(root / 'NOTICES.md').write_text(''.join(parts))
