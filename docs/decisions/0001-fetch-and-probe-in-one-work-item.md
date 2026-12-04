# 0001. Fetch and probe run in one work item

**Status:** accepted, M1.

## Context

The spec lists fetch and probe as separate stages. Probe needs the source on
local disk, so as separate items probe would have to land on the worker that
fetched, or download the source again.

## Decision

One `fetch` work item downloads the source and runs ffprobe. The worker returns
the size, SHA-256 and the ffprobe JSON together. The control plane records two
`stage_runs` (`fetch` and `probe`) so the status timeline still shows both, then
builds the plan and creates one `encode` item per rung.

The worker keeps the source in `scratch/sources/<run_id>/` for the run's encode
items. An encode item that lands on a worker without the source downloads it
again from the presigned URL and checks the SHA-256 from the fetch. A mismatch
fails permanently: the source changed under the same URL.

## Consequences

- One fewer round trip and no second download in the common, one-worker case.
- Encode items carry the source URL, so a presigned URL that expires before the
  encodes run fails them with `source_expired`. PATCH with a fresh URL resumes.
- Cached sources are pruned after `SOURCE_CACHE_TTL` (default 6 hours).
