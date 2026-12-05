# 0010. Reprocessing, deleting and webhooks

**Status:** accepted, M6. Refines 0009.

## Decision

- **Viewers keep the old run until the new one is complete.** Otherwise a reprocess would
  drop them from the full ladder to one low quality for a while. Only a first run is shown
  progressively.
- A superseded run's files are removed after the tenant's `superseded_run_retention_days`
  (7), counted from when its replacement was complete. Links to it work until then.
- **Deleting** cancels the work, then removes the index and all files. If a worker was busy,
  the files are removed again two minutes later, because it can keep uploading until its
  next heartbeat. The `external_ref` is free at once. The record goes after 30 days.
- **Webhook retries are rows, not job retries.** A delivery says when it is due, and a job
  claims it before sending. A lost job therefore delays an event but does not lose it.
- Webhooks have their own job threads, so a slow receiver cannot delay publishing.
- Locks are taken in the order work items, runs, video. Two items of a run that fail at the
  same moment can still deadlock; Postgres ends one, and it runs again.
