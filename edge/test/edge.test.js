// Runs the Worker in workerd (Cloudflare's runtime) with a local R2 bucket.
import assert from "node:assert/strict"
import { createHmac, generateKeyPairSync, sign } from "node:crypto"
import { createServer } from "node:http"
import { after, before, test } from "node:test"
import { createTestHarness } from "wrangler"
import { validToken, verifyJwt } from "../src/auth.ts"
import { allowed } from "../src/cors.ts"
import { frameFor } from "../src/frames.ts"
import { viewPoint } from "../src/views.ts"

const HOST = "https://media.iglesium.com"
const uid = { open: "a".repeat(32), closed: "b".repeat(32) }
const path = (video, file, run = "run_1") => `ten_1/${video}/${run}/${file}`
const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 })
let server, bucket, engine, frameRequests

before(async () => {
  frameRequests = []
  engine = createServer(async (request, response) => {
    let body = ""
    for await (const chunk of request) body += chunk
    const frame = JSON.parse(body)
    frameRequests.push({ ...frame, auth: request.headers.authorization, url: request.url })
    if (frame.time === 7) return response.writeHead(429).end("{}")
    if (frame.time === 8) return response.writeHead(504).end("{}")
    await bucket.put(`v/${path("vid_open", `frames/t${frame.time}_h${frame.height}.jpg`)}`, "frame", { httpMetadata: { contentType: "image/jpeg" } })
    response.end("{}")
  })
  await new Promise((resolve) => engine.listen(0, "127.0.0.1", resolve))

  server = createTestHarness({
    workers: [{
      configPath: new URL("../wrangler.jsonc", import.meta.url),
      vars: { OUTPUT_PREFIX: "v/", ENGINE_API_URL: `http://127.0.0.1:${engine.address().port}` },
      secrets: { PLAYBACK_TOKEN_SECRETS: "new,old", EDGE_SECRET: "edge" },
    }],
  })
  await server.listen()
  bucket = (await server.getWorker().getEnv()).BUCKET
  const put = (key, body, contentType, cacheControl = "public, max-age=31536000, immutable") =>
    bucket.put(`v/${key}`, body, { httpMetadata: { contentType, cacheControl } })
  for (const [name, visibility] of [["open", "public"], ["closed", "signed"]]) {
    const video = `vid_${name}`
    const entry = { video_id: video, tenant_id: "ten_1", run_id: "run_1", visibility, height: 720, duration: 60, segment_seconds: 6 }
    await put(`index/${video}.json`, JSON.stringify(entry), "application/json", "public, max-age=30")
    await put(`index/uid/${uid[name]}.json`, JSON.stringify(entry), "application/json", "public, max-age=30")
    await put(path(video, "hls/master.m3u8"), "#EXTM3U master", "application/vnd.apple.mpegurl", "public, max-age=300")
    await put(path(video, "hls/360p/index.m3u8"), "#EXTM3U rung", "application/vnd.apple.mpegurl", "public, max-age=300")
    await put(path(video, "hls/360p/seg_00001.m4s"), "0123456789", "video/mp4")
    await put(path(video, "transcript/transcript.json"), "{}", "application/json")
  }
  const jwk = publicKey.export({ format: "jwk" })
  await put("keys/k1.json", JSON.stringify({ tenant_id: "ten_1", jwk }), "application/json")
  await put("keys/k2.json", JSON.stringify({ tenant_id: "ten_2", jwk }), "application/json")
})
after(async () => {
  await server?.close()
  engine?.close()
})

const get = (url, init) => server.fetch(`${HOST}/${url}`, init)
async function expect(url, status, body, init) {
  const response = await get(url, init)
  const text = await response.text()
  assert.equal(response.status, status, `${url}: ${text}`)
  if (body !== undefined) assert.equal(text, body, url)
  return response
}

function token(video, { run = "run_1", secret = "new", expires = Date.now() / 1000 + 60 } = {}) {
  const expiry = Math.floor(expires)
  return `${expiry}.${createHmac("sha256", secret).update(`${video}.${run}.${expiry}`).digest("base64url")}`
}
function jwt(claims, { kid = "k1", alg = "RS256" } = {}) {
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url")
  const signed = `${part({ alg, kid })}.${part({ exp: Date.now() / 1000 + 60, ...claims })}`
  return `${signed}.${sign("sha256", signed, privateKey).toString("base64url")}`
}

test("a public video plays without a token, a signed one only with a valid token", async () => {
  await expect(path("vid_open", "hls/master.m3u8"), 200, "#EXTM3U master")
  const file = path("vid_closed", "hls/master.m3u8")
  await expect(file, 403)
  for (const good of [token("vid_closed"), token("vid_closed", { secret: "old" })]) {
    const response = await expect(`t/${good}/${file}`, 200, "#EXTM3U master")
    assert.equal(response.headers.get("cache-control"), "private, max-age=300")
  }
  for (const bad of [
    token("vid_open"), token("vid_closed", { run: "run_2" }), token("vid_closed", { secret: "guess" }),
    token("vid_closed", { secret: "" }), token("vid_closed", { expires: Date.now() / 1000 - 1 }),
    token("vid_closed").replace(/^\d/, "9"), "nonsense", "",
  ]) await expect(`t/${bad}/${file}`, 403)
  // Now cached: still closed to viewers without a token.
  await expect(file, 403)
})

test("accepts a token minted by the API (the same example is in its specs)", async () => {
  assert.ok(await validToken("4102444800.ZQyWyqlevjrJVOoRrc2lzRRL81xYX9I9AspAuou2pQs", "vid_1", "run_1", ["vector-secret"]))
  const jwt = "eyJhbGciOiJIUzI1NiIsImtpZCI6ImVuZ2luZSJ9.eyJzdWIiOiJjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjYyIsImtpZCI6ImVuZ2luZSIsImV4cCI6NDEwMjQ0NDgwMH0.hXIoCOmV0INQ-X4d6NZafVOEnki0QvMKi8efmTTOlGY"
  assert.deepEqual(await verifyJwt(jwt, () => null, ["old", "vector-secret"]), { uid: "c".repeat(32), tenant: null })
  assert.equal(await verifyJwt(jwt, () => null, ["old"]), null)
  assert.equal(await verifyJwt(jwt, () => null, []), null)
})

test("Stream-style URLs take a uid or a JWT, and playlists resolve below them", async () => {
  await expect(`${uid.open}/manifest/video.m3u8`, 200, "#EXTM3U master")
  await expect(`${uid.open}/manifest/360p/index.m3u8`, 200, "#EXTM3U rung")
  await expect(`${uid.closed}/manifest/video.m3u8`, 403)
  await expect(`${jwt({ sub: uid.closed })}/manifest/360p/seg_00001.m4s`, 200, "0123456789")
  // Cloudflare's own tokens carry times as text.
  const soon = String(Math.floor(Date.now() / 1000) + 60)
  await expect(`${jwt({ sub: uid.closed, exp: soon, nbf: "1" })}/manifest/video.m3u8`, 200)
  for (const bad of [
    jwt({ sub: uid.closed, exp: "soon" }), jwt({ sub: uid.closed, accessRules: [{ type: "any", action: "allow" }] }),
    jwt({ sub: uid.closed, exp: 1 }), jwt({ sub: uid.closed, nbf: Date.now() / 1000 + 60 }),
    jwt({ sub: uid.closed }, { kid: "unknown" }), jwt({ sub: uid.closed }, { kid: "../index/vid_open" }),
    jwt({ sub: uid.closed }, { kid: "k2" }), // another tenant's key
    jwt({ sub: uid.closed }, { alg: "none" }), `${jwt({ sub: uid.closed }).slice(0, -8)}AAAAAAAA`,
  ]) await expect(`${bad}/manifest/video.m3u8`, 403)
})

test("only playable files are served", async () => {
  for (const file of ["transcript/transcript.json", "hls/360p/rendition.json", "hls/../transcript/transcript.json", "hls/missing/index.m3u8", ""]) {
    await expect(path("vid_open", file), 404)
  }
  await expect("ten_2/vid_open/run_1/hls/master.m3u8", 404)
  await expect("ten_1/vid_none/run_1/hls/master.m3u8", 404)
  await expect("index/vid_open.json", 404)
  await expect(`objects/v/${path("vid_closed", "hls/master.m3u8")}`, 404) // the cache's own keys
  await expect(path("vid_open", "hls/master.m3u8"), 405, undefined, { method: "POST" })
})

test("ranges, with and without the cache", async () => {
  const segment = path("vid_open", "hls/360p/seg_00001.m4s")
  for (let i = 0; i < 2; i++) {
    const response = await expect(segment, 206, "234", { headers: { Range: "bytes=2-4" } })
    assert.equal(response.headers.get("content-range"), "bytes 2-4/10")
    const full = await expect(segment, 200, "0123456789")
    assert.equal(full.headers.get("content-type"), "video/mp4")
    assert.equal(full.headers.get("cache-control"), "public, max-age=31536000, immutable")
  }
  const head = await expect(segment, 200, "", { method: "HEAD" })
  assert.equal(head.headers.get("content-length"), "10")
})

test("CORS for the listed origins", async () => {
  const file = path("vid_open", "hls/master.m3u8")
  for (const [origin, ok] of [
    ["https://iglesium.com", true], ["https://app.iglesium.com", true],
    ["https://eviliglesium.com", false], ["http://app.iglesium.com", false], ["https://iglesium.com.evil.test", false],
  ]) {
    const response = await get(file, { headers: { Origin: origin } })
    await response.text()
    assert.equal(response.headers.get("access-control-allow-origin"), ok ? origin : null, origin)
  }
  const preflight = await get(file, { method: "OPTIONS", headers: { Origin: "https://iglesium.com" } })
  assert.equal(preflight.status, 204)
  assert.equal(preflight.headers.get("access-control-allow-headers"), "Range")
})

test("the list can also allow every site", () => {
  assert.ok(allowed("https://grace-church.example", "*"))
  assert.ok(!allowed("https://grace-church.example", "https://iglesium.com"))
})

test("frames are made once, and never replaced by another picture", async () => {
  const thumbnail = `${uid.open}/thumbnails/thumbnail.jpg`
  await expect(`${thumbnail}?time=4.6s&height=700`, 200, "frame")
  await expect(`${path("vid_open", "thumbnail.jpg")}?time=5&height=720`, 200, "frame")
  assert.deepEqual(frameRequests, [{ run_id: "run_1", time: 5, height: 720, auth: "Bearer edge", url: "/internal/v1/frames" }])
  await expect(`${thumbnail}?time=7s`, 429)
  const late = await expect(`${thumbnail}?time=8s`, 503)
  assert.equal(late.headers.get("cache-control"), "no-store")
  await expect(`${thumbnail}?time=soon`, 404)
  await expect(`${uid.closed}/thumbnails/thumbnail.jpg`, 403)
})

test("frame requests are limited to a few per video", () => {
  const frame = (query, height = 720, duration = 60.2) => {
    const found = frameFor(new URLSearchParams(query), { height, duration })
    return found && `${found.time}/${found.height}`
  }
  assert.equal(frame(""), "0/720")
  assert.equal(frame("time=1m2s&height=1"), "60/180")
  assert.equal(frame("time=12.5s&height=5000"), "13/720")
  assert.equal(frame("time=3", 240), "3/180")
  assert.equal(frame("time=3", 144), "3/144")
  for (const bad of ["time=-1", "time=1e9", "height=0", "height=x"]) assert.equal(frame(bad), null, bad)
})

test("each delivered segment counts once", () => {
  const entry = { tenant_id: "ten_1", video_id: "vid_1", segment_seconds: 5.9 }
  const point = (file, { status = 200, ...init } = {}) => viewPoint(new Request(HOST, init), status, { entry, run: "run_1", file })
  const segment = "hls/720p/seg_00002.m4s"
  assert.deepEqual(point(segment), { indexes: ["vid_1"], blobs: ["ten_1", "vid_1", "run_1", "720p", ""], doubles: [5.9] })
  assert.ok(point(segment, { status: 206, headers: { Range: "bytes=0-99" } }))
  assert.equal(point(segment, { status: 206, headers: { Range: "bytes=100-199" } }), null)
  assert.equal(point(segment, { method: "HEAD" }), null)
  assert.equal(point(segment, { status: 404 }), null)
  assert.equal(point("hls/720p/init.mp4"), null)
})
