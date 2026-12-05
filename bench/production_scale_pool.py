"""Fixed pool fixture and independent checks for the production scale harness."""

import json


POOL_TICKETS = 50
POOL_LIMIT = 25


def seed_operations():
    yield dict(method="allocation.pool_put",
               params=dict(name="limited", expected_revision="0", limit=str(POOL_LIMIT)))
    for index in range(POOL_TICKETS):
        yield dict(method="allocation.ticket_policy_put",
                   params=dict(ticket_id=f"t-{index:04}", expected_revision="0",
                               required_capabilities=[], pools=["limited"]))


def verify_assignments(directory, ticket_count, client_count):
    """Compare every committed selection with creation order and pool occupancy."""
    available = list(range(ticket_count))
    active = set()
    finished = set()
    pool_occupied = peak_occupancy = pooled_claims = skipped_full_pool = 0
    for path in sorted((directory / "transactions").glob("*.json")):
        transaction = json.loads(path.read_text(encoding="utf-8"))
        key = transaction["key"]
        if key.endswith(":claim"):
            result = transaction["response"]["result"]
            actual = int(result["claim"]["ticket_id"][2:])
            expected = next((index for index in available
                             if index >= POOL_TICKETS or pool_occupied < POOL_LIMIT), None)
            if actual != expected:
                raise ValueError(f"claim at revision {transaction['sequence']} "
                                 f"selected {actual}, expected {expected}")
            if actual >= POOL_TICKETS and available[0] < POOL_TICKETS:
                skipped_full_pool += 1
            available.remove(actual)
            active.add(actual)
            if actual < POOL_TICKETS:
                pool_occupied += 1
                pooled_claims += 1
                peak_occupancy = max(peak_occupancy, pool_occupied)
        elif key.endswith(":finish"):
            changes = transaction["events"]["changes"]
            tickets = [int(data["id"][2:]) for kind, data in changes if kind == "Ticket_put"]
            if len(tickets) != 1 or tickets[0] not in active:
                raise ValueError(f"finish at revision {transaction['sequence']} lacks its active claim")
            ticket = tickets[0]
            active.remove(ticket)
            finished.add(ticket)
            if ticket < POOL_TICKETS:
                pool_occupied -= 1
    if active or len(finished) != client_count:
        raise ValueError("pool fixture did not finish every uniquely selected ticket")
    return dict(exact_selections=len(finished), pool_limit=POOL_LIMIT,
                pool_tickets=POOL_TICKETS, pooled_claims=pooled_claims,
                peak_occupancy=peak_occupancy, skipped_full_pool=skipped_full_pool)
