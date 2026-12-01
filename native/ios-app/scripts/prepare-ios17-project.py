#!/usr/bin/env python3
"""Generate a separate iOS 17 jailbreak project from the ordinary app spec."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[3]
APP = ROOT / "native/ios-app"


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise RuntimeError("The upstream project changed; review the iOS 17 override")
    return text.replace(old, new, 1)


def project(source):
    result = replace_once(source, 'name: Poki\n', 'name: PokiJailbreak\n')
    result = replace_once(result, '    iOS: "18.0"', '    iOS: "17.0"')
    result = replace_once(result,
        '  PiSwift:\n    url: https://github.com/xibbon/PiSwift.git\n    revision: 13f157d78ec2eb1ed95d5623518ec92f8aaf7ef0 # v1.6.0',
        '  PiSwift:\n    path: ../../build/ios17-deps/PiSwift\n'
        '  Icli:\n    url: https://github.com/owngoal-dev/icli.git\n'
        '    revision: bd25a1d08ce951e10ac4ee572f432550525bd353 # 1.0.0, as used by Apelin')
    result = replace_once(result, '    POKI_BUNDLE_ID: nz.zheha.poki', '    POKI_BUNDLE_ID: nz.zheha.poki.ios17')
    result = replace_once(result, '    POKI_APP_GROUP: group.nz.zheha.poki', '    POKI_APP_GROUP: group.nz.zheha.poki.ios17')
    result = replace_once(result, '        CFBundleDisplayName: $(POKI_DISPLAY_NAME)',
        '        CFBundleDisplayName: $(POKI_DISPLAY_NAME)\n        PokiJailbreakBuild: true\n'
        '        PokiAutomationBackend: icli-1.0.0')
    result = replace_once(result, '    POKI_DISPLAY_NAME: Poki', '    POKI_DISPLAY_NAME: Poki iOS 17')
    result = replace_once(result, '      - path: Shared\n      # The gym',
        '      - path: Shared\n      - path: compat/Licenses\n        buildPhase: resources\n      # The gym')
    result = replace_once(result, '      - target: PokiWidgets\n',
        '      - target: PokiWidgets\n'
        '      - package: Icli\n        product: IcliKit\n'
        '      - package: Icli\n        product: IcliLaunch\n'
        '      - package: Icli\n        product: IcliSystem\n')
    result = replace_once(result,
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS: $(inherited) POKI_APP $(POKI_SIRI_TOOLS_FLAG)',
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS: $(inherited) POKI_APP POKI_JAILBREAK\n'
        '        GCC_PREPROCESSOR_DEFINITIONS: ["$(inherited)", "POKI_JAILBREAK=1"]')
    return result


if __name__ == "__main__":
    subprocess.run(["python3", str(APP / "scripts/prepare-ios17-dependencies.py")], check=True)
    spec = APP / "project-ios17.generated.yml"
    spec.write_text(project((APP / "project-base.yml").read_text()))
    print("Generated native/ios-app/project-ios17.generated.yml; normal projects are unchanged")
