#!/usr/bin/env python3
"""Build the shared GMP runtime from pinned source and stage relocatable executables."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

# Keep the sibling Mach-O inspect.py from shadowing Python's inspect module.
sys.path[0] = str(Path(__file__).resolve().parents[1])
from verify import (
    MACOS_GMP_LIBRARY, MACOS_GMP_LOAD, MACOS_GMP_SOURCE, MACOS_GMP_URL, MACOS_GMP_VERSION,
    gmp_notices,
)


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def stage_executable(source, target):
    shutil.copyfile(source, target)
    target.chmod(0o755)
    linked = subprocess.check_output(["otool", "-L", target], text=True)
    dependencies = [line.strip().split(" (", 1)[0] for line in linked.splitlines()[1:]]
    gmp = [path for path in dependencies if Path(path).name == "libgmp.10.dylib"]
    if not gmp and target.name == "workgraph":
        raise ValueError("Workgraph executable has no expected GMP 10 linkage")
    if len(gmp) > 1:
        raise ValueError("Unexpected multiple GMP dependencies in " + target.name)
    if gmp:
        run("install_name_tool", "-change", gmp[0], MACOS_GMP_LOAD, target)
    run("codesign", "--force", "--sign", "-", target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("core", type=Path)
    parser.add_argument("--ui", type=Path)
    args = parser.parse_args()
    args.destination.mkdir(mode=0o700)
    root = args.destination.resolve()
    (root / "bin").mkdir()
    (root / "lib").mkdir()
    archive = root / MACOS_GMP_SOURCE
    archive.parent.mkdir()
    run("curl", "--fail", "--location", "--retry", "3", MACOS_GMP_URL, "-o", archive)
    # Validate the pinned archive before passing it to the system extractor.
    gmp_notices(archive.read_bytes())
    run("tar", "-xf", archive, "-C", root)
    source = root / f"gmp-{MACOS_GMP_VERSION}"
    environment = dict(os.environ, MACOSX_DEPLOYMENT_TARGET="11.0", CC="/usr/bin/clang",
                       CFLAGS="-O2 -arch arm64 -mcpu=apple-m1",
                       LDFLAGS="-Wl,-headerpad_max_install_names")
    run("./configure", "--disable-static", "--enable-shared", "--disable-cxx",
        cwd=source, env=environment)
    run("make", "-j", str(min(8, os.cpu_count() or 1)), cwd=source, env=environment)
    library = root / MACOS_GMP_LIBRARY
    shutil.copyfile(source / ".libs/libgmp.10.dylib", library)
    run("install_name_tool", "-id", MACOS_GMP_LOAD, library)
    run("codesign", "--force", "--sign", "-", library)
    stage_executable(args.core, root / "bin/workgraph")
    if args.ui:
        stage_executable(args.ui, root / "bin/workgraph-ui")


if __name__ == "__main__":
    main()
