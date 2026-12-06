#!/usr/bin/env python3
"""Validate complete source/native bundles before extraction or installed execution.

Hashes establish agreement between the supplied archives, not publisher identity.
The embedded native record describes inspection; runtime qualification is separate.
"""
import argparse
from dataclasses import dataclass
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import re
import tarfile
import unicodedata


DIGEST = re.compile(r"[0-9a-f]{64}")
MACOS_GMP_VERSION = "6.3.0"
MACOS_GMP_SHA256 = "a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898"
MACOS_GMP_URL = f"https://ftp.gnu.org/gnu/gmp/gmp-{MACOS_GMP_VERSION}.tar.xz"
MACOS_GMP_LIBRARY = "lib/libgmp.10.dylib"
MACOS_GMP_LOAD = "@loader_path/../" + MACOS_GMP_LIBRARY
MACOS_GMP_SOURCE = f"third-party-source/gmp-{MACOS_GMP_VERSION}.tar.xz"
NATIVE_SOURCE_FILES = frozenset({
    "README.md", "AGENTS.md", "skills/workgraph/SKILL.md", "engineering-standards.md", "LICENSE",
    "tools/check_skill.py", "tools/generate_api_reference.py", "tools/generate_discovery_reference.py", "skills/workgraph/scripts/wgx.sh",
    "skills/workgraph/scripts/wgx_dashboard.py",
    "skills/workgraph/scripts/input-cache.py",
    "tools/installed_smoke.py", "packaging/macos/inspect.py", "packaging/verify.py",
    "docs/migration.md", "docs/history-reliability.md", "docs/remote-cli.md", "docs/remote-https.md",
})


def required_native_source_files(version):
    # The HTTPS guide first shipped with 0.10. Preserve verification of older archives.
    if re.fullmatch(r"0\.[0-9](?:\.[0-9]+)+", version):
        return NATIVE_SOURCE_FILES - {"docs/remote-https.md"}
    return NATIVE_SOURCE_FILES


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(value):
    return (json.dumps(value, sort_keys=True, indent=2) + "\n").encode()


def unique_object(pairs):
    result = {}
    for name, value in pairs:
        if name in result:
            raise ValueError("Duplicate JSON field: " + name)
        result[name] = value
    return result


def decode(data):
    def nonfinite(value):
        raise ValueError("Non-JSON numeric constant: " + value)
    return json.loads(data, object_pairs_hook=unique_object, parse_constant=nonfinite)


def safe_name(name):
    if (not isinstance(name, str) or not name or "\\" in name or "\x00" in name
            or name.startswith("/") or any(part in {"", ".", ".."} for part in name.split("/"))):
        raise ValueError("Unsafe archive-relative path: " + str(name))
    return name


def validate_notices(files):
    """Check the collector's actual inventory against every declared license text."""
    prefix = "THIRD_PARTY_NOTICES/"
    inventory = decode(files[prefix + "INVENTORY.json"])
    if type(inventory["schema"]) is not int or inventory["schema"] != 1 \
            or not isinstance(inventory["packages"], list) or not inventory["packages"]:
        raise ValueError("Missing dependency notice package inventory")
    identities = set()
    declared = {prefix + "INVENTORY.json", prefix + "README.md"}
    for package in inventory["packages"]:
        name, version = safe_name(package["name"]), safe_name(package["version"])
        if "/" in name or "/" in version or (name, version) in identities:
            raise ValueError("Invalid or duplicate dependency identity")
        identities.add((name, version))
        licenses = package["license_files"]
        if not isinstance(licenses, dict):
            raise ValueError("Invalid dependency license inventory")
        if package["source_url_opam"] and not licenses:
            raise ValueError("Dependency source has no license texts: " + name)
        for relative, digest in licenses.items():
            path = prefix + name + "/" + version + "/" + safe_name(relative)
            if not isinstance(digest, str) or not DIGEST.fullmatch(digest) or sha(files[path]) != digest:
                raise ValueError("Dependency notice hash mismatch: " + path)
            declared.add(path)
    actual = {name for name in files if name.startswith(prefix)}
    if actual != declared:
        raise ValueError("Dependency notice files disagree with inventory")


def gmp_notices(source):
    """Return the pinned GMP release's attribution and license texts."""
    if sha(source) != MACOS_GMP_SHA256:
        raise ValueError("Bundled GMP source checksum mismatch")
    with tarfile.open(fileobj=io.BytesIO(source), mode="r:xz") as archive:
        return {name: archive.extractfile(f"gmp-{MACOS_GMP_VERSION}/{name}").read()
                for name in ("AUTHORS", "COPYING", "COPYING.LESSERv3", "COPYINGv2", "COPYINGv3")}


def validate_native_runtime(platform, files, *inspections):
    """The only admitted private load is the exact manifested GMP runtime and source."""
    for inspection in inspections:
        dependencies = inspection.get("dependencies", [])
        if not isinstance(dependencies, list) or any(not isinstance(name, str) for name in dependencies):
            raise ValueError("Invalid native inspection dependencies")
        if platform == "macos-arm64" and any(
                name != MACOS_GMP_LOAD and not name.startswith(("/usr/lib/", "/System/Library/"))
                for name in dependencies):
            raise ValueError("Unsupported dependency in macOS native inspection")
        linked = MACOS_GMP_LOAD in dependencies
        library = inspection.get("bundled_gmp")
        if linked != (library is not None):
            raise ValueError("Native inspection GMP evidence disagrees with linked dependencies")
        if linked and (platform != "macos-arm64" or not isinstance(library, dict)
                or library.get("path") != MACOS_GMP_LIBRARY
                or library.get("sha256") != sha(files.get(MACOS_GMP_LIBRARY, b""))):
            raise ValueError("Bundled GMP library disagrees with the native inspection")
    if not any(inspection.get("bundled_gmp") for inspection in inspections):
        return set()
    if not files.get(MACOS_GMP_LIBRARY) or MACOS_GMP_SOURCE not in files:
        raise ValueError("Missing bundled GMP library or corresponding source")
    notices = gmp_notices(files[MACOS_GMP_SOURCE])
    prefix = f"THIRD_PARTY_NOTICES/gmp/{MACOS_GMP_VERSION}/source/"
    if any(files.get(prefix + name) != data for name, data in notices.items()):
        raise ValueError("Bundled GMP notices disagree with pinned source")
    inventory = decode(files["THIRD_PARTY_NOTICES/INVENTORY.json"])
    gmp = [entry for entry in inventory["packages"] if entry["name"] == "gmp"]
    provenance = {"path": MACOS_GMP_SOURCE, "url": MACOS_GMP_URL, "sha256": MACOS_GMP_SHA256}
    if len(gmp) != 1 or gmp[0]["version"] != MACOS_GMP_VERSION or gmp[0].get("source") != provenance:
        raise ValueError("Bundled GMP provenance disagrees with pinned source")
    return {MACOS_GMP_LIBRARY, MACOS_GMP_SOURCE}


@dataclass(frozen=True)
class Bundle:
    root: str
    manifest: dict
    files: dict
    modes: dict


def read_archive(path):
    """Read one root of regular files, validating exact inventory and all hashes."""
    files, modes, roots, directories, names = {}, {}, set(), set(), set()
    portable_names = {}
    with tarfile.open(path, "r:gz") as archive:
        for member in archive:
            name = safe_name(member.name.rstrip("/") if member.isdir() else member.name)
            if name in names:
                raise ValueError("Duplicate archive member: " + name)
            names.add(name)
            parts = PurePosixPath(name).parts
            for index in range(1, len(parts) + 1):
                prefix = "/".join(parts[:index])
                portable = unicodedata.normalize("NFD", prefix).casefold()
                previous = portable_names.setdefault(portable, prefix)
                if previous != prefix:
                    raise ValueError("Archive names collide on a case-insensitive/normalizing filesystem")
            roots.add(parts[0])
            if member.isdir():
                if member.mode != 0o755:
                    raise ValueError("Archive directory mode must be0755: " + name)
                directories.add(name)
            elif member.isfile() and len(parts) > 1:
                relative = "/".join(parts[1:])
                expected_mode = 0o755 if relative in {"dev", "dev-ui", "bin/workgraph", "bin/workgraph-ui"} or relative.endswith(".sh") else 0o644
                if member.mode != expected_mode:
                    raise ValueError("Unexpected archive file mode: " + name)
                files[relative] = archive.extractfile(member).read()
                modes[relative] = member.mode
            else:
                raise ValueError("Archive contains a link, special file or root file: " + name)
    if len(roots) != 1:
        raise ValueError("Expected exactly one archive root")
    root = roots.pop()
    full_files = {root + "/" + name for name in files}
    for name in full_files | directories:
        if any(str(parent) in full_files for parent in PurePosixPath(name).parents):
            raise ValueError("Archive file is also a parent directory: " + name)
    for directory in directories:
        if directory != root and not any((root + "/" + name).startswith(directory + "/") for name in files):
            raise ValueError("Unreferenced archive directory: " + directory)
    manifest = decode(files.pop("MANIFEST.json"))
    declared = manifest["files"]
    if set(files) != set(declared):
        raise ValueError("Archive file inventory disagrees with manifest")
    for name, digest in declared.items():
        safe_name(name)
        if not isinstance(digest, str) or not DIGEST.fullmatch(digest) or sha(files[name]) != digest:
            raise ValueError("Archive file hash mismatch: " + name)
    identity = manifest["source_identity"]
    if not isinstance(identity, str) or not DIGEST.fullmatch(identity):
        raise ValueError("Invalid source identity")
    if manifest["kind"] == "source":
        if root != "workgraph-" + manifest["version"] or identity != sha(encode(declared)):
            raise ValueError("Source root or identity disagrees with source contents")
    elif manifest["kind"] in {"native", "ui-native"}:
        prefix = "workgraph-ui-" if manifest["kind"] == "ui-native" else "workgraph-"
        if root != prefix + manifest["version"] + "-" + manifest["platform"]:
            raise ValueError("Native root disagrees with target")
        if modes.get("bin/workgraph") != 0o755:
            raise ValueError("Native executable must have mode0755")
        if manifest["kind"] == "ui-native" and modes.get("bin/workgraph-ui") != 0o755:
            raise ValueError("UI executable must have mode0755")
    else:
        raise ValueError("Unknown archive kind")
    return Bundle(root, manifest, files, modes)


def verify_pair(source, native):
    """Validate source agreement, complete installed guides, notices and provenance."""
    if native.manifest["kind"] == "ui-native":
        from ui_bundle import verify_ui_pair
        return verify_ui_pair(source, native)
    if source.manifest["kind"] != "source" or native.manifest["kind"] != "native":
        raise ValueError("Expected source and native archives")
    if not required_native_source_files(source.manifest["version"]).issubset(source.files):
        raise ValueError("Source package lacks required offline native guides/tools")
    for field in ("version", "source_identity"):
        if source.manifest[field] != native.manifest[field]:
            raise ValueError("Source/native mismatch: " + field)
    expected = {name for name in source.files
                if name in NATIVE_SOURCE_FILES or name.startswith(("docs/", "skills/"))}
    record = decode(native.files["QUALIFICATION.json"])
    if (record["schema"] != 1 or record["status"] != "inspection-only"
            or record["platform"] != native.manifest["platform"]
            or record["source_identity"] != native.manifest["source_identity"]
            or record["executable_sha256"] != sha(native.files["bin/workgraph"])
            or not isinstance(record["inspection"], dict)):
        raise ValueError("Native inspection record disagrees with executable/source/target")
    runtime = validate_native_runtime(native.manifest["platform"], native.files, record["inspection"])
    if runtime and record["inspection"].get("sha256") != record["executable_sha256"]:
        raise ValueError("Native Mach-O inspection does not bind the exact executable")
    additions = {"bin/workgraph", "QUALIFICATION.json"} | runtime
    actual = {name for name in native.files if not name.startswith("THIRD_PARTY_NOTICES/")}
    if actual != expected | additions:
        raise ValueError("Native package source file inventory is incomplete or unexpected")
    for name in expected:
        if source.files[name] != native.files[name]:
            raise ValueError("Native/source content mismatch: " + name)
    validate_notices(native.files)
    return {"status": "passed", "files": len(native.files),
            "source_identity": native.manifest["source_identity"],
            "executable_sha256": record["executable_sha256"]}


def regular_files(directory):
    paths = set()
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("Expected real installed directory: " + str(directory))
    for path in directory.rglob("*"):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError("Installed link or special file: " + str(path))
        if path.is_file():
            paths.add(path.relative_to(directory).as_posix())
    return paths


def verify_installation(native, directory, *, rpm=False):
    """Check exact installed inventory; RPM uses the spec's explicit path mapping."""
    if rpm:
        ui = native.manifest["kind"] == "ui-native"
        package = "workgraph-ui" if ui else "workgraph"
        doc = directory / ("usr/share/doc/" + package)
        licenses = directory / ("usr/share/licenses/" + package)
        def location(name):
            if name in {"bin/workgraph", "bin/workgraph-ui"}:
                return directory / "usr" / name
            if name in {"LICENSE", "ui-package/frontend-notices.txt"} or name.startswith("THIRD_PARTY_NOTICES/"):
                return licenses / name
            return doc / name
        expected_doc = {name for name in native.files if location(name).is_relative_to(doc)} | {"MANIFEST.json"}
        expected_licenses = {name for name in native.files if location(name).is_relative_to(licenses)}
        if regular_files(doc) != expected_doc or regular_files(licenses) != expected_licenses:
            raise ValueError("Installed RPM inventory differs from native archive")
        manifest_path = doc / "MANIFEST.json"
    else:
        if regular_files(directory) != set(native.files) | {"MANIFEST.json"}:
            raise ValueError("Installed native inventory differs from native archive")
        def location(name):
            return directory / name
        manifest_path = directory / "MANIFEST.json"
    if decode(manifest_path.read_bytes()) != native.manifest:
        raise ValueError("Installed manifest differs from archive")
    for name, data in native.files.items():
        path = location(name)
        if (path.is_symlink() or not path.is_file() or sha(path.read_bytes()) != sha(data)
                or path.stat().st_mode & 0o7777 != native.modes[name]):
            raise ValueError("Installed native hash mismatch: " + name)


def extract(native, directory):
    """Write validated in-memory files into an existing empty real directory."""
    if regular_files(directory) or any(directory.iterdir()):
        raise ValueError("Extraction directory must be empty")
    root = directory / native.root
    root.mkdir(mode=0o755)
    for name, data in {**native.files, "MANIFEST.json": encode(native.manifest)}.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as output:
            output.write(data)
        path.chmod(native.modes[name])
    verify_installation(native, root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path)
    parser.add_argument("source", type=Path)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--extract", type=Path)
    action.add_argument("--installation", type=Path)
    parser.add_argument("--rpm", action="store_true")
    args = parser.parse_args()
    if args.rpm and not args.installation:
        parser.error("--rpm requires --installation filesystem root")
    native, source = read_archive(args.native), read_archive(args.source)
    report = verify_pair(source, native)
    if args.extract:
        extract(native, args.extract)
    if args.installation:
        verify_installation(native, args.installation, rpm=args.rpm)
    print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    main()
