#!/usr/bin/env python3
"""Prepare boring-sys 5.7's Apple build dispatch without changing Cargo's cache.

Only the build script changes. BoringSSL's crypto/TLS sources remain untouched.
The copy lives in Cargo's ignored target directory and is selected with --config.
"""
import json
import shutil
import subprocess
import sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
metadata = json.loads(subprocess.check_output(['cargo', 'metadata', '--format-version', '1', '--manifest-path', str(root / 'quiche-bindgen/Cargo.toml')], text=True))
package = next(p for p in metadata['packages'] if p['name'] == 'boring-sys')
if package['version'] != '5.7.2':
    raise SystemExit('Review the Apple build patch before using a new boring-sys version')
source = Path(package['manifest_path']).parent
tvos = len(sys.argv) > 1 and sys.argv[1] == 'tvos'
output = root / ('quiche-bindgen/target/boring-sys-apple-tvos' if tvos else 'quiche-bindgen/target/boring-sys-apple')
if source.resolve() == output.resolve():
    raise SystemExit('Run this preparer without the boring-sys Cargo patch override')
if not output.exists():
    shutil.copytree(source, output)
p = output / 'build/main.rs'
text = (source / 'build/main.rs').read_text()
def replace(old, new):
    global text
    if text.count(old) != 1:
        raise SystemExit(f'boring-sys build script changed: review the Apple patch ({old!r})')
    text = text.replace(old, new)
arms = []
for target, clang, system, minimum in [
    ('aarch64-apple-ios-macabi', 'arm64-apple-ios13.1-macabi', 'Darwin', ''),
    ('x86_64-apple-ios-macabi', 'x86_64-apple-ios13.1-macabi', 'Darwin', ''),
    ('aarch64-apple-tvos', 'arm64-apple-tvos10.0', 'tvOS', '10.0'),
    ('aarch64-apple-tvos-sim', 'arm64-apple-tvos14.0-simulator', 'tvOS', '14.0'),
    ('x86_64-apple-tvos', 'x86_64-apple-tvos10.0-simulator', 'tvOS', '10.0'),
]:
    params = [('CMAKE_SYSTEM_NAME', system), ('CMAKE_OSX_DEPLOYMENT_TARGET', minimum)]
    params += [(f'CMAKE_{language}_COMPILER_TARGET', clang) for language in ['C', 'CXX', 'ASM']]
    arms.append(f'        "{target}" => params.extend([{", ".join(f"({json.dumps(k)}, {json.dumps(v)})" for k, v in params)}]),')
replace('        params.push(("CMAKE_MACOSX_BUNDLE", "OFF"));\n    }\n',
        '        params.push(("CMAKE_MACOSX_BUNDLE", "OFF"));\n    }\n    match config.target.as_str() {\n'
        + '\n'.join(arms) + '\n        _ => {}\n    }\n')
# boring-sys has neither Mac Catalyst nor the Intel tvOS simulator.
replace('        ("macos", _, "") => "macosx",\n',
        '        ("macos", _, "") | ("ios", _, "macabi") => "macosx",\n        ("tvos", "x86_64", "") => "appletvsimulator",\n')
if not p.exists() or p.read_text() != text:
    p.write_text(text)
print(output)
