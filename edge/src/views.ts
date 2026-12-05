const SEGMENT = /^hls\/(\w+)\/seg_\d+\.m4s$/

interface Viewed {
  entry: { tenant_id: string; video_id: string; segment_seconds: number }
  run: string
  file: string
}

/**
 * The analytics data point for a delivered segment, or null for anything else.
 * GET /v1/usage adds them up, so the order of the fields matters to UsageReport in the API.
 */
export function viewPoint(request: Request, status: number, { entry, run, file }: Viewed): AnalyticsEngineDataPoint | null {
  const rung = SEGMENT.exec(file)?.[1]
  const range = request.headers.get("Range")
  // A player that fetches a segment in pieces watches it once.
  if (!rung || request.method !== "GET" || status >= 300 || (range && !range.startsWith("bytes=0-"))) return null
  return {
    indexes: [entry.video_id],
    blobs: [entry.tenant_id, entry.video_id, run, rung, String(request.cf?.country ?? "")],
    doubles: [entry.segment_seconds],
  }
}
