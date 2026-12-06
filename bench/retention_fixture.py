"""Optional matched archive fixture for the buffered history benchmark."""

import asyncio
import base64
import hashlib

CLOSED_SESSIONS = tuple(f"closed-{index}" for index in range(16))


def payload(session, index):
    return hashlib.shake_256(f"{session}:{index}".encode()).digest(65536)


async def prepare(rpc, root):
    """Both control and treatment start with the same policy and closed sessions."""
    destination = root / "cold"
    destination.mkdir()
    reference = None
    for number, session in enumerate(CLOSED_SESSIONS):
        await rpc.mutate(
            "session.create",
            "work",
            f"cold-create-{number}",
            session_id=session,
            title=session,
        )
        events = [
            dict(
                client_id=f"cold-{index}",
                role="assistant",
                kind="message",
                phase="completed",
                payload=dict(
                    kind="inline",
                    bytes_base64=base64.b64encode(payload(session, index)).decode(),
                ),
            )
            for index in range(16)
        ]
        params = dict(session_id=session, events=events)
        await rpc.mutate("session.append", "work", f"cold-append-{number}", **params)
        await rpc.mutate(
            "session.archive", "work", f"cold-close-{number}", session_id=session
        )
        if number == 0:
            receipt = await rpc.mutate(
                "session.append", "work", "cold-append-0", **params
            )
            reference = receipt["data"]["events"][0]
    policy = dict(
        enabled=True,
        destination=str(destination),
        min_age_days="0",
        high_percent="99",
        low_percent="90",
        reserve_bytes="0",
        max_bytes="134217728",
        max_items="32",
    )
    await rpc.mutate(
        "workspace.retention_configure", "work", "benchmark-retention", policy=policy
    )
    return reference


async def run(rpc, start, reference, delay):
    clock = asyncio.get_running_loop().time
    await asyncio.sleep(max(0, start + delay - clock()))
    submitted = clock() - start
    initial = await rpc.mutate(
        "workspace.retention_run", "work", "archive-during-load-0"
    )
    async with asyncio.timeout(60):
        while True:
            await asyncio.sleep(0.2)
            job = await status(rpc)
            assert job["id"] == initial["data"]["id"], job
            observed = clock() - start
            if job["phase"] != "queued":
                break
    assert job["phase"] == "completed", job
    history = job["result"]["history"]
    assert int(history["sessions"]) == len(CLOSED_SESSIONS), job
    assert history["reclaim_error"] is None, job
    response = await rpc.call(
        "history.payload",
        dict(
            workspace_id="work",
            event_ref=reference,
            max_bytes="1048576",
            length="65536",
        ),
    )
    assert base64.b64decode(response["data"]["bytes_base64"], validate=True) == payload(
        "closed-0", 0
    )
    return dict(submitted_s=submitted, observed_complete_s=observed, job=job)


async def status(rpc):
    return (
        await rpc.call(
            "workspace.retention_status", {"workspace_id": "work"}, record=False
        )
    )["data"]["job"]
