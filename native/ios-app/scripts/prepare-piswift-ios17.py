#!/usr/bin/env python3
# PiSwift for iOS 17: its manifest asks for iOS 18, and its Synchronization.Mutex needs iOS 18.
# Writes build/ios17-deps/PiSwift (the pinned revision, patched); project-base.yml builds it as a local package.
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
REVISION = '13f157d78ec2eb1ed95d5623518ec92f8aaf7ef0'
URL = 'https://github.com/xibbon/PiSwift.git'
DEST = ROOT / 'build/ios17-deps/PiSwift'
SHIM = ROOT / 'native/ios-app/compat/PokiLegacyMutex.swift'
# The targets behind the PiSwiftAgent, PiSwiftAI and PiSwiftMCP products that Poki links.
TARGETS = ['PiSwiftAI', 'PiSwiftSchema', 'PiSwiftAgent', 'PiSwiftMCP', 'PiSwiftTelemetry']


def git(*args):
    subprocess.run(['git', '-C', str(DEST), *args], check=True)


shutil.rmtree(DEST, ignore_errors=True)
DEST.mkdir(parents=True)
git('init', '-q')
git('fetch', '-q', '--no-tags', '--depth=1', URL, REVISION)
git('checkout', '-q', '--detach', REVISION)

manifest = DEST / 'Package.swift'
text = manifest.read_text()
if text.count('.iOS(.v18)') != 1:
    sys.exit('PiSwift manifest changed: expected exactly one .iOS(.v18)')
manifest.write_text(text.replace('.iOS(.v18)', '.iOS(.v17)'))

shim = SHIM.read_text()
files = 0
for target in TARGETS:
    used = False
    for path in sorted((DEST / 'Sources' / target).rglob('*.swift')):
        source = path.read_text()
        if not re.search(r'\bSynchronization\b', source):
            continue
        keep = '' if 'import Foundation\n' in source else 'import Foundation\n'
        source = source.replace('import Synchronization\n', keep, 1)
        source = re.sub(r'\bMutex\b', 'PokiLegacyMutex', source)
        if re.search(r'\bSynchronization\b', source):
            sys.exit(f'{path}: uses Synchronization beyond Mutex')
        path.write_text(source)
        used = True
        files += 1
    if used:
        (DEST / 'Sources' / target / 'PokiLegacyMutex.swift').write_text(shim)
print(f'PiSwift {REVISION[:8]} for iOS 17: {files} files use the Mutex stand-in')
