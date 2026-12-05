import { type SigningKey, validToken, verifyJwt } from "./auth"
import { allowed } from "./cors"
import { frameFor } from "./frames"
import { viewPoint } from "./views"

export interface Env {
  BUCKET: R2Bucket
  VIEWS?: AnalyticsEngineDataset
  OUTPUT_PREFIX: string
  ALLOWED_ORIGINS: string
  ENGINE_API_URL: string
  /** Comma-separated: the current secret, then the previous one. */
  PLAYBACK_TOKEN_SECRETS: string
  EDGE_SECRET: string
}

/** index/{video_id}.json and index/uid/{compat_uid}.json, written by Playback::Index in the API. */
interface Entry {
  video_id: string
  tenant_id: string
  run_id: string
  visibility: "public" | "signed"
  height: number
  duration: number
  /** Average length of a segment. */
  segment_seconds: number
}

interface Target {
  entry: Entry
  run: string
  /** Below the run's prefix. */
  file: string
  signed: boolean
}

// The raw transcript and the audio file are not for viewers: GET /v1/videos/:id/artifacts.
const PLAYABLE = /^(hls\/(master|[\w]+\/index)\.m3u8|hls\/\w+\/(init\.mp4|seg_\d+\.m4s)|poster\.jpg|thumbs\/sprite\.(jpg|vtt)|thumbnail\.jpg)$/

export default {
  async fetch(request, env, ctx): Promise<Response> {
    const response = await handle(request, env, ctx)
    const headers = new Headers(response.headers)
    const origin = request.headers.get("Origin")
    headers.append("Vary", "Origin")
    if (origin && allowed(origin, env.ALLOWED_ORIGINS)) {
      headers.set("Access-Control-Allow-Origin", origin)
      headers.set("Access-Control-Expose-Headers", "Content-Length, Content-Range")
      if (request.method === "OPTIONS") {
        headers.set("Access-Control-Allow-Methods", "GET, HEAD")
        headers.set("Access-Control-Allow-Headers", "Range")
        headers.set("Access-Control-Max-Age", "86400")
      }
    }
    headers.set("X-Content-Type-Options", "nosniff")
    return new Response(request.method === "HEAD" ? null : response.body, { status: response.status, headers })
  },
} satisfies ExportedHandler<Env>

async function handle(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  if (request.method === "OPTIONS") return new Response(null, { status: 204 })
  if (request.method !== "GET" && request.method !== "HEAD") return fail(405, "method not allowed")

  const url = new URL(request.url)
  const target = await authorize(url, env, ctx)
  if (target instanceof Response) return target
  const prefix = `${env.OUTPUT_PREFIX}${target.entry.tenant_id}/${target.entry.video_id}/${target.run}/`

  let response: Response | null
  if (target.file === "thumbnail.jpg") response = await frame(url, target, prefix, env, ctx)
  else response = await object(prefix + target.file, request, env, ctx)
  if (!response) return fail(404, "not found")

  const point = viewPoint(request, response.status, target)
  if (point) env.VIEWS?.writeDataPoint(point)
  if (target.signed) {
    response = new Response(response.body, response)
    response.headers.set("Cache-Control", (response.headers.get("Cache-Control") ?? "").replace("public", "private"))
  }
  return response
}

/**
 * Finds what a URL points at and checks that the viewer may have it. URL shapes:
 *   /{tenant}/{video}/{run}/...            public videos
 *   /t/{token}/{tenant}/{video}/{run}/...  with a native token
 *   /{uid or JWT}/manifest/video.m3u8      as Cloudflare Stream's; also .../thumbnails/thumbnail.jpg
 * Tokens sit in the path so that the relative URLs in playlists keep them.
 */
async function authorize(url: URL, env: Env, ctx: ExecutionContext): Promise<Target | Response> {
  const parts = url.pathname.slice(1).split("/")
  const notFound = () => fail(404, "not found")

  if (parts[1] === "manifest" || parts[1] === "thumbnails") {
    const [id, kind, ...rest] = parts as [string, string, ...string[]]
    const name = rest.join("/")
    const file = kind === "thumbnails" ? name : `hls/${name === "video.m3u8" ? "master.m3u8" : name}`
    if (!PLAYABLE.test(file)) return notFound()
    const grant = id.includes(".") ? await verifyJwt(id, (kid) => json<SigningKey>(`keys/${kid}.json`, url, env, ctx)) : null
    if (id.includes(".") && !grant) return fail(403, "invalid or expired token")
    const uid = grant?.uid ?? id
    if (!/^[0-9a-f]{32}$/.test(uid)) return notFound()
    const entry = await json<Entry>(`index/uid/${uid}.json`, url, env, ctx)
    if (!entry) return notFound()
    // Any tenant's key is valid, but only for that tenant's videos.
    if (grant ? grant.tenant !== entry.tenant_id : entry.visibility !== "public") return fail(403, "a valid token is required")
    return { entry, run: entry.run_id, file, signed: grant !== null }
  }

  const token = parts[0] === "t" ? parts[1] : undefined
  const [tenant, video, run, ...rest] = token === undefined ? parts : parts.slice(2)
  const file = rest.join("/")
  if (!/^ten_\w+$/.test(tenant ?? "") || !/^vid_\w+$/.test(video ?? "") || !/^run_\w+$/.test(run ?? "") || !PLAYABLE.test(file)) return notFound()
  if (token !== undefined) {
    const secrets = env.PLAYBACK_TOKEN_SECRETS.split(",").filter(Boolean)
    if (!(await validToken(token, video!, run!, secrets))) return fail(403, "invalid or expired token")
  }
  const entry = await json<Entry>(`index/${video}.json`, url, env, ctx)
  if (!entry || entry.tenant_id !== tenant) return notFound()
  if (token === undefined && entry.visibility !== "public") return fail(403, "a valid token is required")
  return { entry, run: run!, file, signed: token !== undefined }
}

/** Serves an object, from the edge cache when it can. Viewers with different tokens share the cache. */
async function object(key: string, request: Request, env: Env, ctx: ExecutionContext): Promise<Response | null> {
  const cache = caches.default
  const cacheKey = new URL(`/objects/${key}`, request.url).href
  const range = request.headers.get("Range")
  const cached = await cache.match(new Request(cacheKey, range ? { headers: { Range: range } } : {}))
  if (cached) return cached

  let found: R2ObjectBody | null
  try {
    found = await env.BUCKET.get(key, range ? { range: request.headers } : {})
  } catch (error) {
    if (range && String(error).includes("10039")) return fail(416, "range not satisfiable")
    throw error
  }
  if (!found) return null
  const headers = new Headers({ ETag: found.httpEtag, "Accept-Ranges": "bytes" })
  found.writeHttpMetadata(headers)
  const part = found.range as { offset?: number; length?: number } | undefined
  if (range && part?.length !== undefined && part.length < found.size) {
    const offset = part.offset ?? 0
    headers.set("Content-Range", `bytes ${offset}-${offset + part.length - 1}/${found.size}`)
    headers.set("Content-Length", String(part.length))
    return new Response(found.body, { status: 206, headers })
  }
  headers.set("Content-Length", String(found.size))
  const response = new Response(found.body, { headers })
  ctx.waitUntil(cache.put(cacheKey, response.clone()))
  return response
}

/** Reads a small JSON file. Changes, such as a video becoming signed, take up to its max-age to show. */
async function json<T>(name: string, url: URL, env: Env, ctx: ExecutionContext): Promise<T | null> {
  const response = await object(env.OUTPUT_PREFIX + name, new Request(url), env, ctx)
  return response?.ok ? response.json<T>() : null
}

/** Serves one frame of the video. The engine makes it the first time it is asked for. */
async function frame(url: URL, target: Target, prefix: string, env: Env, ctx: ExecutionContext): Promise<Response | null> {
  const wanted = frameFor(url.searchParams, target.entry)
  if (!wanted || !target.entry.height) return null
  const key = `${prefix}frames/t${wanted.time}_h${wanted.height}.jpg`
  const plain = new Request(url)
  const existing = await object(key, plain, env, ctx)
  if (existing || !env.ENGINE_API_URL) return existing

  let status = 503
  try {
    const answer = await fetch(`${env.ENGINE_API_URL}/internal/v1/frames`, {
      method: "POST",
      headers: { Authorization: `Bearer ${env.EDGE_SECRET}`, "Content-Type": "application/json" },
      body: JSON.stringify({ run_id: target.run, ...wanted }),
      signal: AbortSignal.timeout(15_000),
    })
    if (answer.ok) return object(key, plain, env, ctx)
    if (answer.status === 429) status = 429
  } catch {
    // The engine is unreachable or slow.
  }
  // Not another picture instead: the caller may be about to keep this one.
  const response = fail(status, "the frame is not available yet")
  response.headers.set("Retry-After", "5")
  return response
}

function fail(status: number, message: string): Response {
  return new Response(`${message}\n`, { status, headers: { "Content-Type": "text/plain", "Cache-Control": "no-store" } })
}
