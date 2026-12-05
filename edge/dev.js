// Runs the edge Worker on this machine against the Compose stack, for scripts/edge-test.sh
// and for trying playback in a browser.
//
//   EDGE_SECRET=... PLAYBACK_TOKEN_SECRETS=... node dev.js [PORT]
//
// Locally the Worker has its own R2 bucket, not Garage's. This copies Garage's objects
// into it at the start, and each frame the engine makes.
import { execFileSync } from "node:child_process"
import { createServer } from "node:http"
import { createTestHarness } from "wrangler"

const env = process.env
const prefix = "video-engine/"
const garage = `${env.GARAGE_URL ?? "http://localhost:3900"}/${env.OUTPUT_BUCKET || "iglesium-video-engine-dev"}`
const credentials = `${env.R2_ACCESS_KEY_ID || "GK0000000000000000000000de"}:${env.R2_SECRET_ACCESS_KEY || `${"0".repeat(61)}dev`}`
const s3 = (path, ...args) =>
  execFileSync("curl", ["-fsS", "--aws-sigv4", "aws:amz:garage:s3", "--user", credentials, ...args, `${garage}${path}`], { maxBuffer: 1 << 28 })

async function copy(key) {
  const response = s3(`/${key}`, "-i")
  const end = response.indexOf("\r\n\r\n")
  const headers = new Headers(response.subarray(0, end).toString().split("\r\n").slice(1).map((line) => line.split(/: (.*)/).slice(0, 2)))
  await bucket.put(key, response.subarray(end + 4), {
    httpMetadata: { contentType: headers.get("content-type"), cacheControl: headers.get("cache-control") },
  })
}

const engine = createServer(async (request, response) => {
  let body = ""
  for await (const chunk of request) body += chunk
  const answer = await fetch(`${env.API_URL ?? "http://localhost:3000"}${request.url}`, {
    method: request.method, body, headers: { authorization: request.headers.authorization, "content-type": "application/json" },
  })
  const { run_id, time, height } = JSON.parse(body)
  if (answer.ok) await copy(runs.get(run_id) + `frames/t${time}_h${height}.jpg`)
  response.writeHead(answer.status).end(await answer.text())
})
await new Promise((resolve) => engine.listen(0, "127.0.0.1", resolve))

const server = createTestHarness({
  workers: [{
    configPath: new URL("wrangler.jsonc", import.meta.url),
    vars: { ENGINE_API_URL: `http://127.0.0.1:${engine.address().port}`, ALLOWED_ORIGINS: "http://localhost:8088" },
    secrets: { PLAYBACK_TOKEN_SECRETS: env.PLAYBACK_TOKEN_SECRETS, EDGE_SECRET: env.EDGE_SECRET },
  }],
})
await server.listen()
const bucket = (await server.getWorker().getEnv()).BUCKET
const runs = new Map()
for (let token = ""; token !== undefined;) {
  const page = s3(`?${token && `continuation-token=${encodeURIComponent(token)}&`}list-type=2&prefix=${encodeURIComponent(prefix)}`).toString()
  for (const [, key] of page.matchAll(/<Key>([^<]+)<\/Key>/g)) {
    await copy(key)
    const run = /^.*?\/(run_\w+)\//.exec(key)
    if (run) runs.set(run[1], run[0])
  }
  token = /<NextContinuationToken>([^<]+)</.exec(page)?.[1]
}

// The Worker only knows its production host, so requests go through a small proxy.
const port = Number(process.argv[2] ?? 8787)
createServer(async (request, response) => {
  const { host, connection, ...headers } = request.headers
  const answer = await server.fetch(`https://media.iglesium.com${request.url}`, { method: request.method, headers, redirect: "manual" })
  response.writeHead(answer.status, Object.fromEntries(answer.headers))
  response.end(Buffer.from(await answer.arrayBuffer()))
}).listen(port, () => console.log(`edge Worker on http://localhost:${port}`))
