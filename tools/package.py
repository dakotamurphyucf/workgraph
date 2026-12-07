#!/usr/bin/env python3
"""Create local source/native preview bundles; never builds, installs or publishes.

Usage: python3 tools/package.py NEW_ABSOLUTE_DIRECTORY
       [--binary ABS_EXECUTABLE --platform PLATFORM --notices DIRECTORY]
       [--macos-runtime STAGING_DIRECTORY --qualification FILE]
       [--ui-binary ABS_EXECUTABLE --ui-manifest FILE --ui-notices FILE]
Only explicit source directories are included, never _build, local data or notes.
"""
import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import tarfile
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "packaging"))
from verify import (MACOS_GMP_LIBRARY, MACOS_GMP_SOURCE, MACOS_GMP_SHA256, MACOS_GMP_URL,
                    MACOS_GMP_VERSION, NATIVE_SOURCE_FILES, decode, gmp_notices,
                    validate_native_runtime, validate_notices)
from source_inputs import collect
from source_version import source_version
from ui_bundle import UI_SOURCE_FILES, UiInputs, ui_files


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(value):
    return (json.dumps(value, sort_keys=True, indent=2) + "\n").encode()


def archive(destination, root_name, files, metadata):
    manifest = {**metadata, "files": {name: sha(data) for name, (data, _) in sorted(files.items())}}
    files = {**files, "MANIFEST.json": (encode(manifest), 0o644)}
    with destination.open("xb") as output:
        with gzip.GzipFile(filename="", mode="wb", fileobj=output, mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w", format=tarfile.PAX_FORMAT) as bundle:
                directory = tarfile.TarInfo(root_name)
                directory.type, directory.mode = tarfile.DIRTYPE, 0o755
                bundle.addfile(directory)
                for name, (data, mode) in sorted(files.items()):
                    entry = tarfile.TarInfo(root_name + "/" + name)
                    entry.size, entry.mode = len(data), mode
                    bundle.addfile(entry, io.BytesIO(data))
    return sha(destination.read_bytes())


def package_gmp(runtime, notices):
    """Add only the shared library, pinned source archive and upstream notices."""
    files = {}
    for relative in (MACOS_GMP_LIBRARY, MACOS_GMP_SOURCE):
        path = runtime / relative
        if path.is_symlink() or not path.is_file():
            raise ValueError("Missing regular macOS runtime file: " + relative)
        files[relative] = (path.read_bytes(), 0o644)
    archive = files[MACOS_GMP_SOURCE][0]
    licenses = {}
    prefix = "THIRD_PARTY_NOTICES/"
    for name, data in gmp_notices(archive).items():
        relative = "source/" + name
        licenses[relative] = sha(data)
        notices[f"{prefix}gmp/{MACOS_GMP_VERSION}/{relative}"] = (data, 0o644)
    inventory = decode(notices[prefix + "INVENTORY.json"][0])
    inventory["packages"].append({
        "name": "gmp", "version": MACOS_GMP_VERSION, "declared_license_opam": None,
        "source_url_opam": None, "source_checksums_opam": None, "license_files": licenses,
        "scope": "Bundled macOS shared library used by the TLS cryptography stack",
        "license": "LGPL-3.0-or-later OR GPL-2.0-or-later",
        "source": {"path": MACOS_GMP_SOURCE, "url": MACOS_GMP_URL, "sha256": MACOS_GMP_SHA256},
    })
    notices[prefix + "INVENTORY.json"] = (encode(inventory), 0o644)
    readme = notices[prefix + "README.md"][0] + b"\n## Bundled macOS GMP\n\n"
    readme += (f"Workgraph uses GNU GMP {MACOS_GMP_VERSION} under the LGPL-3.0-or-later terms. "
               f"The matching source archive is `{MACOS_GMP_SOURCE}`. "
               "The shared library can be replaced with a compatible, ad-hoc signed build. "
               "The upstream notices and license texts are in the gmp/ directory.\n").encode()
    notices[prefix + "README.md"] = (readme, 0o644)
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--platform", choices=["macos-arm64", "linux-aarch64", "almalinux-10-x86_64"])
    parser.add_argument("--notices", type=Path,
                        help="dependency license texts and inventory for this binary's toolchain")
    parser.add_argument("--qualification", type=Path,
                        help="JSON native inspection record embedded in the archive")
    parser.add_argument("--macos-runtime", type=Path,
                        help="macOS staging tree with the relocatable dylib and pinned source")
    parser.add_argument("--ui-binary", type=Path)
    parser.add_argument("--ui-manifest", type=Path)
    parser.add_argument("--ui-notices", type=Path)
    parser.add_argument("--ui-qualification", type=Path)
    args = parser.parse_args()
    ui_group = [args.ui_binary, args.ui_manifest, args.ui_notices]
    if any(ui_group) and (not all(ui_group) or not args.binary):
        parser.error("optional UI packaging requires --ui-binary, --ui-manifest, --ui-notices and paired core arguments")
    if args.ui_qualification and not args.ui_binary:
        parser.error("--ui-qualification requires --ui-binary")
    if args.qualification and not args.binary:
        parser.error("--qualification requires --binary")
    if bool(args.binary) != bool(args.platform):
        parser.error("--binary and --platform must be provided together")
    if bool(args.binary) != bool(args.notices):
        parser.error("native packages require --notices; source-only packages must omit it")
    if (args.platform == "macos-arm64") != bool(args.macos_runtime):
        parser.error("macOS native packages require --macos-runtime")
    if args.macos_runtime and (not args.qualification or (args.ui_binary and not args.ui_qualification)):
        parser.error("macOS native packages require inspection of every executable")
    if not args.destination.is_absolute():
        parser.error("destination must be absolute and fresh")
    root = Path(__file__).resolve().parent.parent
    version = source_version(root)
    files = collect(root)
    source_identity = sha(encode({name: sha(data) for name, (data, _) in sorted(files.items())}))
    binary = args.binary.resolve(strict=True).read_bytes() if args.binary else None
    notices = {}
    if args.notices:
        if args.notices.is_symlink() or not args.notices.is_dir():
            parser.error("--notices must name a real directory")
        for path in sorted(args.notices.rglob("*")):
            if path.is_symlink():
                parser.error("notice symlinks are not permitted: " + str(path))
            if path.is_file():
                name = "THIRD_PARTY_NOTICES/" + path.relative_to(args.notices).as_posix()
                notices[name] = (path.read_bytes(), 0o644)
            elif not path.is_dir():
                parser.error("notices must contain only regular files and directories")
        if not notices:
            parser.error("--notices must contain dependency license texts and inventory")
    runtime = package_gmp(args.macos_runtime, notices) if args.macos_runtime else {}
    if args.notices:
        validate_notices({name: data for name, (data, _) in notices.items()})
    ui_additions = None
    ui_inspection = None
    if args.ui_binary:
        ui_inspection = decode(args.ui_qualification.read_bytes()) if args.ui_qualification else {}
        if not isinstance(ui_inspection, dict):
            parser.error("--ui-qualification must be a JSON object")
        ui_additions = ui_files(UiInputs(args.ui_binary.read_bytes(), args.ui_manifest.read_bytes(),
                                        args.ui_notices.read_bytes()),
                                source={name: data for name, (data, _) in files.items()},
                                version=version, source_identity=source_identity,
                                core_binary=binary, inspection=ui_inspection)
    inspection = decode(args.qualification.read_bytes()) if args.qualification else {}
    if not isinstance(inspection, dict):
        parser.error("--qualification inspection record must be a JSON object")
    if runtime:
        runtime_files = {name: data for name, (data, _) in (runtime | notices).items()}
        if validate_native_runtime(args.platform, runtime_files, inspection) != set(runtime):
            parser.error("macOS core inspection must require the staged GMP runtime")
        if inspection.get("sha256") != sha(binary):
            parser.error("macOS core inspection must match the exact executable")
        if ui_inspection is not None:
            validate_native_runtime(args.platform, runtime_files, ui_inspection)
            if ui_inspection.get("sha256") != sha(ui_additions["bin/workgraph-ui"][0]):
                parser.error("macOS UI inspection must match the exact executable")
    args.destination.mkdir(mode=0o700)
    checksums = {}
    stem = "workgraph-" + version
    name = stem + "-source.tar.gz"
    checksums[name] = archive(args.destination / name, stem, files,
                              {"version": version, "kind": "source", "source_identity": source_identity})
    if binary is not None:
        name = stem + "-" + args.platform + ".tar.gz"
        native_files = {name: value for name, value in files.items()
                        if name in NATIVE_SOURCE_FILES
                        or name.startswith(("docs/", "skills/"))}
        native_files["bin/workgraph"] = (binary, 0o755)
        native_files.update(notices)
        native_files.update(runtime)
        record = {"schema": 1, "status": "inspection-only", "platform": args.platform,
                  "source_identity": source_identity, "executable_sha256": sha(binary),
                  "inspection": inspection,
                  "runtime_qualification": "Recorded separately after installed-runtime checks"}
        native_files["QUALIFICATION.json"] = (encode(record), 0o644)
        checksums[name] = archive(args.destination / name, stem + "-" + args.platform, native_files,
                                  {"version": version, "kind": "native", "platform": args.platform,
                                   "source_identity": source_identity})
        if ui_additions is not None:
            ui_native = dict(native_files)
            ui_native.update({name: value for name, value in files.items() if name in UI_SOURCE_FILES})
            ui_native.update(ui_additions)
            ui_stem = "workgraph-ui-" + version + "-" + args.platform
            checksums[ui_stem + ".tar.gz"] = archive(
                args.destination / (ui_stem + ".tar.gz"), ui_stem, ui_native,
                {"version": version, "kind": "ui-native", "platform": args.platform,
                 "source_identity": source_identity})
    (args.destination / "SHA256SUMS").write_text("".join(f"{digest}  {name}\n" for name, digest in sorted(checksums.items())))
    print(json.dumps({"directory": str(args.destination), "version": version, "source_identity": source_identity, "archives": checksums}, sort_keys=True))


if __name__ == "__main__":
    main()
