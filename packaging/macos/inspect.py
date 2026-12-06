#!/usr/bin/env python3
"""Verify staged macOS dependencies and record actual Mach-O deployment targets."""
import json
from pathlib import Path
import platform
import re
import subprocess
import sys

sys.path[0] = str(Path(__file__).resolve().parents[1])
from verify import MACOS_GMP_LIBRARY, MACOS_GMP_LOAD, sha

binary, destination = map(Path, sys.argv[1:3])
label = sys.argv[3] if len(sys.argv) == 4 else 'bin/workgraph'
if label not in {'bin/workgraph', 'bin/workgraph-ui'}:
    raise ValueError('Expected core or UI binary label')

def command(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout

def inspect(path, label, *, dylib=False):
    architectures = command('lipo', '-archs', str(path)).strip().split()
    if architectures != ['arm64']:
        raise SystemExit('Expected an ARM64-only Mach-O file: ' + repr(architectures))
    linked = command('otool', '-L', str(path))
    dependencies = [line.strip().split(' (', 1)[0] for line in linked.splitlines()[1:]]
    if dylib:
        if not dependencies or dependencies[0] != MACOS_GMP_LOAD:
            raise SystemExit('Bundled GMP has an unexpected install name')
        dependencies = dependencies[1:]
    allowed = () if dylib else (MACOS_GMP_LOAD,)
    unsupported = [name for name in dependencies if name not in allowed
                   and not name.startswith(('/usr/lib/', '/System/Library/'))]
    if unsupported:
        raise SystemExit('Unsupported non-system dependencies: ' + repr(unsupported))
    loads = command('otool', '-l', str(path))
    if re.search(r'\bcmd LC_RPATH\b', loads):
        raise SystemExit('Unexpected Mach-O runtime search path')
    minimum = re.search(r'\bminos\s+(\S+)', loads)
    if minimum is None:
        minimum = re.search(r'cmd LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version (\S+)', loads)
    if minimum is None:
        raise SystemExit('Could not establish Mach-O minimum macOS version')
    command('codesign', '--verify', '--strict', str(path))
    signature = subprocess.run(['codesign', '-dv', str(path)], check=True, text=True, capture_output=True)
    return {'architecture': architectures, 'dependencies': dependencies, 'sha256': sha(path.read_bytes()),
            'mach_o_minimum_macos': minimum[1], 'load_commands': loads.replace(str(path), label),
            'code_signature': {'exit_code': signature.returncode, 'details': re.sub(
                r'^Executable=.*$', 'Executable=' + label, signature.stderr, flags=re.M)}}


result = inspect(binary, label)
result['tested_macos'] = platform.mac_ver()[0]
result['signing_scope'] = 'Ad-hoc signing only. No Developer ID signing or notarization.'
if MACOS_GMP_LOAD in result['dependencies']:
    library = binary.parent.parent / MACOS_GMP_LIBRARY
    if library.is_symlink() or not library.is_file():
        raise SystemExit('Missing regular bundled GMP dylib beside the executable')
    gmp = inspect(library, MACOS_GMP_LIBRARY, dylib=True)
    gmp['path'] = MACOS_GMP_LIBRARY
    def minimum(record):
        return tuple(map(int, (record['mach_o_minimum_macos'] + '.0.0').split('.')[:3]))
    if minimum(gmp) > minimum(result):
        raise SystemExit('Bundled GMP raises the executable minimum macOS version')
    result['bundled_gmp'] = gmp
destination.write_text(json.dumps(result, sort_keys=True, indent=2) + '\n')
