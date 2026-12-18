"""Only explicitly named scenes from synthetic test data may leave the disposable runner."""
import json
import os
from pathlib import Path
import re
import shutil
import sys

source, output = map(Path, sys.argv[1:])
output.mkdir(exist_ok=True, parents=True)
for test in json.loads((source / 'manifest.json').read_text()):
    case = test['testIdentifier']
    if output.name == 'grid':
        if 'SelectionSafetyTests/testMovedFileDoesNotSelectReplacementFolder' not in case:
            continue
        pattern = r'WharfLocal-(ready|picked|replacement)'
    else:
        if not any(name in case for name in ('MediaNavigationTests', 'VideoContinuationTests', 'TabletVideoTests')):
            continue
        pattern = r'WharfMedia-([A-Za-z0-9-]+)'
    for item in test['attachments']:
        match = re.fullmatch(pattern + r'(?:_[0-9]+_[A-Fa-f0-9-]+)?\.(png|jpe?g)',
                             item.get('suggestedHumanReadableName', ''))
        if not match:
            continue
        image = source / item['exportedFileName']
        if image.is_symlink() or image.resolve().parent != source.resolve():
            raise ValueError('Invalid screenshot path')
        with image.open('rb') as handle:
            if not handle.read(8).startswith((b'\x89PNG\r\n\x1a\n', b'\xff\xd8\xff')):
                raise ValueError('Expected a screenshot')
        name, ext = match.groups()
        if os.environ.get('TABLET_FOCUS') == 'buttons' and name not in {
            'tablet-header', 'tablet-dismissed', 'more-center', 'more-top', 'more-bottom'
        }:
            continue
        if os.environ.get('TABLET_FOCUS') == 'rotation' and name not in {
            'dark-tablet-movie', 'dark-tablet-after-done', 'dark-tablet-portrait-folder',
            'dark-tablet-portrait-movie', 'dark-tablet-portrait-done'
        }:
            continue
        shutil.copyfile(image, output / f'{name}.{ext}')
        print(f'Exported {output.name}/{name}.{ext}')
if not any(output.iterdir()):
    raise SystemExit('No named synthetic screens matched the requested scenario')
