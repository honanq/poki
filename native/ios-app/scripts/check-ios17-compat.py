#!/usr/bin/env python3
"""Small fail-closed source/package checks; not a substitute for a device test."""
from pathlib import Path
import ast
import importlib.util
import plistlib

ROOT = Path(__file__).resolve().parents[3]
APP = ROOT / "native/ios-app"
SPEC = importlib.util.spec_from_file_location("ios17_project", APP / "scripts/prepare-ios17-project.py")
prepare = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prepare)
base = (APP / "project-base.yml").read_text()
output = prepare.project(base)
assert 'iOS: "18.0"' in base
assert 'iOS: "17.0"' in output and 'iOS: "18.0"' not in output
assert 'name: PokiJailbreak' in output
assert 'path: ../../build/ios17-deps/PiSwift' in output
assert 'url: https://github.com/xibbon/PiSwift.git' not in output
assert 'revision: bd25a1d08ce951e10ac4ee572f432550525bd353' in output
assert 'POKI_JAILBREAK=1' in output and 'POKI_APP POKI_JAILBREAK' in output
assert 'POKI_APP POKI_JAILBREAK' not in base
assert 'POKI_BUNDLE_ID: nz.zheha.poki.ios17' in output
assert 'POKI_APP_GROUP: group.nz.zheha.poki.ios17' in output
assert 'PokiJailbreakBuild: true' in output
assert output.count('product: IcliKit') == 1
for changed in (base.replace('iOS: "18.0"', 'iOS: "19.0"'), base + '\nname: Poki\n'):
    try:
        prepare.project(changed)
    except RuntimeError:
        pass
    else:
        raise AssertionError('Changed upstream spec was not rejected')

with (APP / 'compat/PokiJailbreak.entitlements').open('rb') as f:
    entitlements = plistlib.load(f)
assert entitlements['application-identifier'] == 'nz.zheha.poki.ios17'
assert entitlements['com.apple.security.application-groups'] == ['group.nz.zheha.poki.ios17']
for key in ('com.apple.private.hid.client.event-dispatch', 'com.apple.private.accessibility.inspection',
            'com.apple.QuartzCore.global-capture', 'proc_info-allow'):
    assert entitlements[key] is True
for key in ('task_for_pid-allow', 'com.apple.keystore.device', 'com.apple.private.MobileContainerManager.delete',
            'com.apple.private.xpc.launchd.userspace-reboot', 'com.apple.private.security.no-container'):
    assert key not in entitlements
runtime = (APP / 'Poki/Runtime/JailbreakAutomation.swift').read_text()
assert runtime.startswith('#if POKI_JAILBREAK\n')
assert '@objc(PKJailbreakInProcess)' in runtime
assert 'owner_enable_required' in runtime
assert 'foreground_changed' in runtime
assert 'IcliKit.restoreAccessibilitySwitches' in runtime
assert 'prepareForUnlock() -> Bool { false }' in runtime
model = (APP / 'Poki/App/AppModel.swift').read_text()
assert model.count('PokiJailbreakBuild.setOwnerEnabled(true)') == 1
assert model.count('PokiJailbreakBuild.setOwnerEnabled(false)') >= 3
for script in (APP / 'scripts').glob('*ios17*.py'):
    ast.parse(script.read_text())
print('iOS 17 source/package checks passed; compilation and hardware checks are separate.')
