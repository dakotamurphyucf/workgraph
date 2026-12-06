#!/usr/bin/env python3
"""Qualify the current candidate against a verified, released 0.8.3 executable.

Use --seed-only with --fixture to retain an untouched released registry,
workspaces, exports, and saved requests for independent investigation.
The complete run uses isolated local daemons and synthetic data.
"""

import argparse
import base64
from contextlib import contextmanager, nullcontext
import hashlib
import json
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time


sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "packaging"))
from source_version import source_version

WORKSPACE = "upgrade"
CLOSED = "closed"
ACTOR = "qualification"
BINARY = b"\xff\x00released resource\n" * 2048
PAYLOAD = b"\xff\x00session payload\n" * 640


def require(condition, evidence):
    if not condition:
        raise AssertionError(evidence)


def equal(actual, expected):
    require(actual == expected, {"expected": expected, "observed": actual})


def invoke(executable, *args, error=None):
    command = [str(executable), *map(str, args)]
    result = subprocess.run(command, capture_output=True, text=True, timeout=30)
    require((result.returncode == 0) == (error is None),
            (command, result.returncode, result.stdout, result.stderr))
    try:
        response = json.loads(result.stdout)
    except json.JSONDecodeError as exception:
        raise AssertionError((command, result.stdout, result.stderr)) from exception
    if error is not None:
        equal(response["error"]["data"]["kind"], error)
    return response


@contextmanager
def daemon(executable, registry, log_path):
    # Keep the socket pathname short independently of the user's fixture path.
    with tempfile.TemporaryDirectory(prefix="wg-upgrade-socket-", dir="/tmp") as temporary:
        address = Path(temporary) / "s"
        with log_path.open("wb") as log:
            process = subprocess.Popen(
                [str(executable), "serve", str(registry), str(address)],
                stdout=log, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic() + 15
                while True:
                    require(process.poll() is None and time.monotonic() < deadline,
                            log_path.read_text())
                    try:
                        with socket.socket(socket.AF_UNIX) as connection:
                            connection.settimeout(1)
                            connection.connect(str(address))
                        break
                    except (FileNotFoundError, ConnectionRefusedError):
                        time.sleep(.01)
                client = Client(executable, address)
                equal(client.call("initialize")["data"]["workgraph_api"], "0.7")
                yield client
                client.call("daemon.shutdown")
                equal(process.wait(timeout=15), 0)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()


class Client:
    def __init__(self, executable, address):
        self.executable = executable
        self.address = address

    def call(self, method, *, error=None, **params):
        response = invoke(self.executable, "call", self.address, method,
                          json.dumps(params), error=error)
        return response["result"] if error is None else response["error"]["data"]

    def write(self, method, mutation_id, *, workspace_id=WORKSPACE, **params):
        return self.call(method, workspace_id=workspace_id, actor_id=ACTOR,
                         mutation_id=mutation_id, **params)

    def read(self, method, *, workspace_id=WORKSPACE, **params):
        return self.call(method, workspace_id=workspace_id, **params)

    def ticket(self, address, request_path, ticket_id, error=None):
        return invoke(self.executable, "ticket", "create", address,
                      "--workspace-id", WORKSPACE, "--actor-id", ACTOR,
                      "--ticket-id", ticket_id, "--title", "Released " + ticket_id,
                      "--mutation-id", ticket_id, "--save-request", request_path, error=error)

    def retry(self, path):
        return invoke(self.executable, "retry", self.address, path)

    def export(self, method, destination, **scope):
        job = self.call(method, actor_id=ACTOR, mutation_id=destination.name,
                        destination=str(destination), **scope)["data"]
        deadline = time.monotonic() + 15
        while True:
            job = self.call("export.get", job_id=job["job_id"])["data"]
            if job["status"] == "completed":
                break
            require(job["status"] in ("pending", "queued", "running")
                    and time.monotonic() < deadline, job)
            time.sleep(.01)
        return job


def content(value):
    return {"kind": "inline", "bytes_base64": base64.b64encode(value).decode()}


def event(client_id, payload):
    return {"client_id": client_id, "role": "user", "kind": "message", "phase": "completed",
            "payload": content(payload), "searchable_text": content(b"upgrade history needle")}


def tree(path):
    return {file.relative_to(path).as_posix(): digest(file)
            for file in path.rglob("*") if file.is_file()}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def version(path):
    return json.loads(path.read_text())["version"]


def seed(old, root):
    source = root / "resource.bin"
    source.write_bytes(BINARY)
    with daemon(old, root / "registry", root / "released.log") as client:
        for workspace in (WORKSPACE, CLOSED):
            client.write("workspace.create", "create-" + workspace,
                         workspace_id=workspace, root=str(root / workspace), name=workspace)
        client.write("ticket.create", "closed-ticket", workspace_id=CLOSED,
                     ticket_id="closed-ticket", title="Closed workspace ticket")
        client.write("session.create", "closed-session", workspace_id=CLOSED,
                     session_id="closed-conversation", title="Closed workspace history")
        issued = client.ticket(client.address, root / "issued.json", "issued")
        client.ticket(client.address.with_name("missing"), root / "queued.json",
                      "queued", error="Storage_unavailable")
        transfer = invoke(old, "resource", "upload", client.address, "--workspace-id", WORKSPACE,
                          "--actor-id", ACTOR, "--resource-id", "binary", "--expected-revision", "0",
                          "--mutation-id", "binary-released", "--title", "Released resource",
                          "--file", source, "--save-request", root / "transfer.json")
        client.write("session.create", "session-created", session_id="conversation",
                     title="Release upgrade fixture")
        append_params = {"session_id": "conversation", "events": [event("released", PAYLOAD)]}
        appended = client.write("session.append", "session-released", **append_params)
        equal(appended["meta"]["durable"], True)
        event_ref = appended["data"]["events"][0]
        pinned = client.read("history.get", event_ref=event_ref)
        pin = pinned["meta"]["history_capture"]["head"]
        client.write("session.append", "session-later", session_id="conversation",
                     events=[event("released-later", b"second released event")])
        client.write("workspace.close", "record-known-heads")
        client.write("workspace.open", "reopen-original")
        workspace_export = client.export("workspace.export", root / "workspace-export",
                                         workspace_id=WORKSPACE)
        equal(client.call("export.verify", directory=str(root / "workspace-export"))
              ["data"]["verified"], True)
        set_export = client.export("daemon.export_all", root / "workspace-set-export")
        close_params = {"workspace_id": CLOSED, "actor_id": ACTOR, "mutation_id": "close-original"}
        closed = client.call("workspace.close", **close_params)
        registered = json.loads((root / "registry" / "registry.json").read_text())["workspaces"]
        for workspace in (WORKSPACE, CLOSED):
            for field in ("known_head", "known_history_head"):
                require(registered[workspace][field] is not None, registered[workspace])
        evidence = {
            "issued": issued,
            "workspace_receipt": client.read("workspace.receipt", actor_id=ACTOR,
                                              mutation_id="issued"),
            "closed": closed,
            "registry_receipt": client.call("registry.receipt", actor_id=ACTOR,
                                            mutation_id="close-original"),
            "closed_pin": registered[CLOSED]["known_history_head"],
            "append_params": append_params,
            "appended": appended,
            "pin": pin,
            "pinned": pinned,
            "event_ref": event_ref,
            "ticket": client.read("ticket.read", ticket_id="issued")["data"]["ticket"],
            "transfer": transfer,
            "workspace_export": workspace_export,
            "set_export": set_export,
        }
    for workspace in (WORKSPACE, CLOSED):
        equal(version(root / workspace / "workspace.json"), "6")
    equal(version(root / "registry" / "registry.json"), "5")
    for export in ("workspace-export", "workspace-set-export"):
        equal(version(root / export / "manifest.json"), "6")
    (root / "released-evidence.json").write_text(json.dumps(evidence, indent=2) + "\n")
    print(f"Seeded format-6 workspace roots and exports with released Workgraph 0.8.3 in {root}",
          flush=True)
    return evidence


def registration(client, workspace):
    return {entry["workspace_id"]: entry
            for entry in client.call("workspace.list")["data"]["workspaces"]}[workspace]


def check_released_reads(client, evidence):
    read = client.read
    pinned = read("history.get", event_ref=evidence["event_ref"], head=evidence["pin"])
    equal(pinned, evidence["pinned"])
    payload = read("history.payload", event_ref=evidence["event_ref"], head=evidence["pin"],
                   length="262144")["data"]
    equal(base64.b64decode(payload["bytes_base64"], validate=True), PAYLOAD)
    hits = read("history.search", text="needle", head=evidence["pin"])["data"]
    equal([hit["event_ref"] for hit in hits["items"]], [evidence["event_ref"]])
    resource = read("resource.read_chunk", resource_id="binary", version="1",
                    length="262144")["data"]
    equal(base64.b64decode(resource["data_base64"], validate=True), BINARY)
    equal(read("workspace.receipt", actor_id=ACTOR, mutation_id="issued"),
          evidence["workspace_receipt"])


def live_upgrade(new, root, evidence):
    issued, queued, transfer = (root / filename for filename in
                                ("issued.json", "queued.json", "transfer.json"))
    saved = {path: path.read_bytes() for path in (issued, queued, transfer)}
    closed_descriptor = root / CLOSED / "workspace.json"
    closed_before = tree(root / CLOSED)
    open_before = tree(root / WORKSPACE)
    close_params = {"workspace_id": CLOSED, "actor_id": ACTOR, "mutation_id": "close-original"}
    with daemon(new, root / "registry", root / "upgrade.log") as client:
        opened = registration(client, WORKSPACE)
        equal((opened["open"], opened["open_intent"]), (True, True))
        equal(version(root / WORKSPACE / "workspace.json"), "8")
        open_after = tree(root / WORKSPACE)
        for relative, digest in open_before.items():
            if relative != "workspace.json" and not relative.startswith(".local/"):
                equal(open_after.get(relative), digest)
        closed = registration(client, CLOSED)
        equal((closed["open"], closed["open_intent"]), (False, False))
        equal(tree(root / CLOSED), closed_before)
        client.call("ticket.read", workspace_id=CLOSED, ticket_id="closed-ticket",
                    error="Workspace_closed")
        equal(client.call("registry.receipt", actor_id=ACTOR, mutation_id="close-original"),
              evidence["registry_receipt"])
        for label in ("workspace_export", "set_export"):
            job = evidence[label]
            equal(client.call("export.get", job_id=job["job_id"])["data"], job)
        equal(client.call("workspace.close", **close_params), evidence["closed"])
        client.call("workspace.open", **close_params, error="Idempotency_conflict")
        equal(client.read("ticket.read", ticket_id="issued")["data"]["ticket"],
              evidence["ticket"])
        check_released_reads(client, evidence)
        equal(client.read("session.get", session_id="conversation")["data"]["through"], "2")
        before_retries = tree(root / WORKSPACE)
        equal(client.retry(issued), evidence["issued"])
        equal(client.retry(transfer), evidence["transfer"])
        equal(client.write("session.append", "session-released", **evidence["append_params"]),
              evidence["appended"])
        client.call("ticket.create", workspace_id=WORKSPACE, actor_id=ACTOR,
                    mutation_id="issued", ticket_id="issued", title="Changed",
                    error="Idempotency_conflict")
        equal(tree(root / WORKSPACE), before_retries)
        first_queued = client.retry(queued)
        equal(first_queued["result"]["data"]["ticket_id"], "queued")
        equal(client.retry(queued), first_queued)
        client.write("ticket.update", "new-update", ticket_id="issued",
                     expected_revision="1", title="Edited after upgrade")
        equal(client.read("ticket.read", ticket_id="issued")["data"]["ticket"]["title"],
              "Edited after upgrade")
        client.write("session.append", "new-history", session_id="conversation",
                     events=[event("candidate", b"new history after upgrade")])
        client.write("workspace.open", "open-closed", workspace_id=CLOSED)
        equal(version(closed_descriptor), "8")
        equal(client.read("ticket.read", workspace_id=CLOSED, ticket_id="closed-ticket")
              ["data"]["ticket"]["title"], "Closed workspace ticket")
        closed_capture = client.read("session.get", workspace_id=CLOSED,
                                     session_id="closed-conversation",
                                     head=evidence["closed_pin"])
        equal(closed_capture["meta"]["history_capture"]["head"], evidence["closed_pin"])
        client.write("workspace.close", "close-again", workspace_id=CLOSED)
    print("Automatic open and explicit reopen preserved live data, request bytes and receipts",
          flush=True)

    for restart in (1, 2):
        with daemon(new, root / "registry", root / f"restart-{restart}.log") as client:
            equal(registration(client, WORKSPACE)["open"], True)
            equal(registration(client, CLOSED)["open"], False)
            check_released_reads(client, evidence)
            equal(client.retry(issued), evidence["issued"])
            equal(client.retry(queued), first_queued)
            equal(client.read("ticket.read", ticket_id="issued")["data"]["ticket"]["title"],
                  "Edited after upgrade")
            equal(client.read("session.get", session_id="conversation")["data"]["through"], "3")
    equal({path: path.read_bytes() for path in saved}, saved)
    print("Two candidate restarts preserved pre-upgrade pins and post-upgrade writes", flush=True)


def cold_rollback(old, root, backup, evidence):
    with daemon(old, root / "registry", root / "downgrade.log") as client:
        workspace = registration(client, WORKSPACE)
        equal((workspace["open"], workspace["open_intent"]), (False, True))
        equal(workspace["error"]["kind"], "Unsupported_version")
    upgraded = root / "upgraded"
    upgraded.mkdir()
    for name in ("registry", WORKSPACE, CLOSED):
        (root / name).rename(upgraded / name)
        shutil.copytree(backup / name, root / name)
        equal(tree(root / name), tree(backup / name))
    with daemon(old, root / "registry", root / "rollback.log") as client:
        equal(registration(client, WORKSPACE)["open"], True)
        equal(registration(client, CLOSED)["open"], False)
        check_released_reads(client, evidence)
        equal(client.retry(root / "issued.json"), evidence["issued"])
        equal(client.read("workspace.receipt", actor_id=ACTOR, mutation_id="queued")
              ["data"]["status"], "absent")
        equal(client.read("ticket.read", ticket_id="issued")["data"]["ticket"],
              evidence["ticket"])
        equal(client.read("session.get", session_id="conversation")["data"]["through"], "2")
    print("0.8.3 refused the upgraded workspace and reopened the exact cold backup", flush=True)


def restore_exports(new, root, evidence):
    for label, name, method, workspaces in (
        ("single", "workspace-export", "workspace.restore", (WORKSPACE,)),
        ("set", "workspace-set-export", "daemon.restore_all", (WORKSPACE, CLOSED)),
    ):
        restored = root / ("restore-" + label)
        restored.mkdir()
        export = root / name
        before = tree(export)
        roots = {workspace: str(restored / workspace) for workspace in workspaces}
        params = {"root": roots[WORKSPACE]} if label == "single" else {"roots": roots}
        params.update(directory=str(export), actor_id=ACTOR, mutation_id="restore-" + label)
        with daemon(new, restored / "registry", restored / "daemon.log") as client:
            if label == "single":
                equal(client.call("export.verify", directory=str(export))["data"]["verified"],
                      True)
            receipt = client.call(method, **params)
            for workspace in workspaces:
                entry = registration(client, workspace)
                equal((entry["open"], entry["open_intent"]), (False, False))
                equal(version(restored / workspace / "workspace.json"), "8")
                client.write("workspace.open", "open-" + workspace, workspace_id=workspace)
            check_released_reads(client, evidence)
            equal(client.retry(root / "issued.json"), evidence["issued"])
            equal(client.read("session.get", session_id="conversation")["data"]["through"], "2")
            if label == "set":
                equal(client.read("ticket.read", workspace_id=CLOSED, ticket_id="closed-ticket")
                      ["data"]["ticket"]["title"], "Closed workspace ticket")
        with daemon(new, restored / "registry", restored / "restart.log") as client:
            equal(client.call(method, **params), receipt)
            check_released_reads(client, evidence)
        equal(tree(export), before)
        print(f"Restored released format-6 {label} export into fresh format-8 workspace roots",
              flush=True)


def reject_mixed_export(new, root):
    # Rewrite a private copy so both member manifests and their hashes are
    # individually valid. The only mismatch is the member's export format.
    export = root / "mixed-export"
    shutil.copytree(root / "workspace-set-export", export)
    member = export / "workspaces" / WORKSPACE

    def write(path, value):
        path.write_text(json.dumps(value, sort_keys=True, separators=(",", ":")))

    descriptor = member / "portable/workspace.json"
    descriptor_json = json.loads(descriptor.read_text())
    descriptor_json["version"] = "8"
    write(descriptor, descriptor_json)
    member_manifest = member / "manifest.json"
    member_json = json.loads(member_manifest.read_text())
    member_json["version"] = "8"
    member_json["files"]["portable/workspace.json"] = digest(descriptor)
    write(member_manifest, member_json)
    set_manifest = export / "manifest.json"
    set_json = json.loads(set_manifest.read_text())
    set_json["workspaces"][WORKSPACE] = digest(member_manifest)
    write(set_manifest, set_json)
    before = tree(export)
    rejected = root / "reject-mixed"
    rejected.mkdir()
    roots = {workspace: rejected / workspace for workspace in (WORKSPACE, CLOSED)}
    with daemon(new, rejected / "registry", rejected / "daemon.log") as client:
        equal(client.call("export.verify", directory=str(member))["data"]["verified"], True)
        problem = client.call("daemon.restore_all", directory=str(export), actor_id=ACTOR,
                              mutation_id="mixed-export",
                              roots={workspace: str(path) for workspace, path in roots.items()},
                              error="Corrupt_store")
        equal(problem["message"], "workspace-set export contains mixed formats")
        equal(client.call("workspace.list")["data"]["workspaces"], [])
        equal(client.call("registry.receipt", actor_id=ACTOR, mutation_id="mixed-export")
              ["data"]["status"], "absent")
    require(not any(path.exists() for path in roots.values()), roots)
    equal(tree(export), before)
    print("Rejected a mixed-format set with individually valid, correctly hashed members",
          flush=True)


def qualify(old, new, root, evidence):
    backup = root / "cold-backup"
    backup.mkdir()
    for name in ("registry", WORKSPACE, CLOSED):
        shutil.copytree(root / name, backup / name)
        equal(tree(backup / name), tree(root / name))
    live_upgrade(new, root, evidence)
    cold_rollback(old, root, backup, evidence)
    restore_exports(new, root, evidence)
    reject_mixed_export(new, root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--released", type=Path, required=True)
    parser.add_argument("--candidate", type=Path)
    parser.add_argument("--fixture", type=Path, help="new directory to retain after this run")
    parser.add_argument("--seed-only", action="store_true")
    args = parser.parse_args()
    if args.seed_only and not args.fixture:
        parser.error("--seed-only requires --fixture")
    if not args.seed_only and not args.candidate:
        parser.error("the complete run requires --candidate")
    old = args.released.resolve(strict=True)
    equal(subprocess.check_output([old, "--version"], text=True, timeout=10).strip(), "0.8.3")
    binaries = {old: digest(old)}
    if args.candidate:
        new = args.candidate.resolve(strict=True)
        equal(subprocess.check_output([new, "--version"], text=True, timeout=10).strip(),
              source_version(Path(__file__).resolve().parents[1]))
        binaries[new] = digest(new)
    for binary, checksum in binaries.items():
        print(f"Executable {binary} SHA-256 {checksum}", flush=True)
    if args.fixture:
        args.fixture.mkdir(mode=0o700)
        fixture = nullcontext(args.fixture)
    else:
        fixture = tempfile.TemporaryDirectory(prefix="wg-release-upgrade-")
    with fixture as directory:
        root = Path(directory).resolve(strict=True)
        evidence = seed(old, root)
        if not args.seed_only:
            qualify(old, new, root, evidence)
    equal({binary: digest(binary) for binary in binaries}, binaries)


if __name__ == "__main__":
    main()
