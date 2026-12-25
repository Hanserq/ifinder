#!/usr/bin/env python3
"""Static checks for owner-controlled identity, release channels and local-only dependencies."""
import json
import plistlib
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
problems = []
forbidden = re.compile(
    r'tinycast\.(?:dev|app|com|org)\b|tinycast://|abue[-_. ]?ammar|api\.github\.com/repos/'
    r'|discord\.gg/v2Eeb4QQy3|CSzrQKht5GxZ|UpdatePublicKey|UpdateCheckStore|UpdateInstaller'
    r'|https?://(?:[a-z.]+\.)?ifinder\.dev\b|\.package\(\s*url\s*:', re.IGNORECASE
)
roots = ['iFinder', 'iFinder.xcodeproj', 'Packages', 'Sources', 'Helpers', 'Config',
         'Modules/SceneSearch/Sources', 'Modules/SceneSearch/Package.swift', 'Package.swift']
count = 0
for name in roots:
    folder = root / name
    if not folder.exists():
        problems.append(f'Missing {name}')
        continue
    for file in ([folder] if folder.is_file() else folder.rglob('*')):
        if not file.is_file() or any(p in file.parts for p in ('.build', '.swiftpm', 'Tests', 'xcuserdata')):
            continue
        if file.suffix in {'.provisionprofile', '.mobileprovision', '.p12', '.p8'}:
            problems.append(f'Unexpected signing material in {file.relative_to(root)}')
        if file.suffix not in {'.swift', '.js', '.xcstrings', '.xcconfig', '.plist', '.entitlements',
                               '.pbxproj', '.xcscheme', '.json'}:
            continue
        count += 1
        content = file.read_text()
        for match in forbidden.finditer(content):
            problems.append(f'{file.relative_to(root)} contains {match.group()}')
        if file.suffix == '.xcstrings':
            json.loads(content)
        if file.suffix in {'.plist', '.entitlements'}:
            plistlib.loads(file.read_bytes())

project = (root / 'iFinder.xcodeproj/project.pbxproj').read_text()
for value in ('local.hanser.ifinder;', 'local.hanser.ifinder.dev;', 'IFINDER_URL_SCHEME = ifinder;',
              'IFINDER_URL_SCHEME = "ifinder-dev";', 'Modules/SceneSearch'):
    if value not in project:
        problems.append(f'Missing project setting {value}')
for path in ('iFinder/Features/Updates', 'iFinder/Features/Support'):
    if (root / path).exists():
        problems.append(f'Review reintroduced upstream feature {path}')
if problems:
    raise SystemExit('\n'.join(problems))
print(f'Checked {count} source and configuration files for upstream endpoints and identity settings.')
