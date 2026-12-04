# 0004. Claimed items get a short lease until the worker acknowledges

**Status:** accepted, M1. Found by the end-to-end pipeline test.

## Context

`POST /internal/v1/work_items/claim` long-polls for up to 25 seconds. If the
worker goes away during the poll (restart, deploy, crash), the server cannot
tell: the poll keeps running and can lease an item to a connection nobody reads.
With a 120-second lease and a 30-second retry backoff, that item sat idle for
about 150 seconds and used one of its attempts.

## Decision

- A claim leases the item for 20 seconds (`ACK_WINDOW`), with
  `acknowledged_at` empty.
- The worker sends a heartbeat immediately on receiving an item, before running
  it. The first heartbeat sets `acknowledged_at` and extends the lease to the
  normal 120 seconds. If that heartbeat answers 409, the worker drops the item.
- An expired, unacknowledged lease goes straight back to `available`: no attempt
  used, no backoff, no `last_error_code`. Every claim releases such leases before
  selecting, and the 30-second sweeper does too.
- An acknowledged lease that expires is a failed attempt (`lease_expired`) with
  backoff, as before.

## Consequences

- A lost claim delays an item by at most about 20 seconds instead of 150.
- Workers must acknowledge promptly; the reference agent does so before any work.
- No protocol version bump: no worker had shipped with version 1.
