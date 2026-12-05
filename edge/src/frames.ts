const HEIGHTS = [180, 360, 720, 1080]

/**
 * Turns ?time=&height= into one of a limited number of frames: whole seconds, a few
 * heights, never larger than the video. Null when there is no such frame.
 */
export function frameFor(query: URLSearchParams, video: { height: number; duration: number }): { time: number; height: number } | null {
  const match = /^(?:(\d{1,3})h)?(?:(\d{1,4})m)?(?:(\d{1,6}(?:\.\d+)?)s?)?$/.exec(query.get("time") ?? "0")
  const wanted = Number(query.get("height") ?? 720)
  if (!match || !(wanted > 0)) return null
  const seconds = Number(match[1] ?? 0) * 3600 + Number(match[2] ?? 0) * 60 + Number(match[3] ?? 0)
  const last = Math.max(0, Math.ceil(video.duration) - 1)
  const available = HEIGHTS.filter((height) => height <= video.height)
  return {
    time: Math.min(Math.round(seconds), last),
    height: available.find((height) => height >= wanted) ?? available.at(-1) ?? video.height,
  }
}
