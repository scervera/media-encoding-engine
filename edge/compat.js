// The Stream calls IGLESIUM makes, through Cloudflare's own SDK (scripts/compat-test.sh).
//
//   node compat.js create SOURCE_URL    prints the uid when the video is ready
//   node compat.js play UID KID PEM     plays it through the edge Worker
//   node compat.js delete UID
import assert from "node:assert/strict"
import { sign } from "node:crypto"
import { readFileSync } from "node:fs"
import Cloudflare from "cloudflare"

const { COMPAT_URL, COMPAT_KEY: apiToken, COMPAT_ACCOUNT: account_id, EDGE_URL } = process.env
const client = new Cloudflare({ apiToken, baseURL: COMPAT_URL, maxRetries: 0 })
const [command, ...args] = process.argv.slice(2)

const commands = {
  async create(url) {
    const created = await client.stream.copy.create({ account_id, url, requireSignedURLs: true, meta: { name: "Compat test" } })
    assert.match(created.uid, /^[0-9a-f]{32}$/)
    assert.equal(created.readyToStream, false)
    for (let i = 0; i < 120; i++) {
      const video = await client.stream.get(created.uid, { account_id })
      if (video.status.state === "ready") {
        assert.equal(video.readyToStream, true)
        assert.equal(video.status.pctComplete, "100.000000")
        assert.ok(video.duration > 0 && video.requireSignedURLs && video.meta.name === "Compat test")
        return console.log(video.uid)
      }
      assert.notEqual(video.status.state, "error")
      await new Promise((resolve) => setTimeout(resolve, 1000))
    }
    assert.fail("the video was not ready in two minutes")
  },

  async play(uid, kid, pemFile) {
    const { token } = await client.stream.token.create(uid, { account_id, exp: Math.floor(Date.now() / 1000) + 600 })
    // As IGLESIUM signs its own tokens (Cloudflare::StreamSigningKey).
    const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url")
    const signed = `${part({ alg: "RS256", kid })}.${part({ sub: uid, kid, exp: Math.floor(Date.now() / 1000) + 600 })}`
    const own = `${signed}.${sign("sha256", signed, readFileSync(pemFile)).toString("base64url")}`

    const status = async (path) => (await fetch(`${EDGE_URL}/${path}`)).status
    assert.equal(await status(`${uid}/manifest/video.m3u8`), 403)
    for (const id of [token, own]) {
      const master = await (await fetch(`${EDGE_URL}/${id}/manifest/video.m3u8`)).text()
      const rung = master.split("\n").find((line) => line && !line.startsWith("#"))
      assert.equal(await status(`${id}/manifest/${rung}`), 200, master)
      assert.equal(await status(`${id}/thumbnails/thumbnail.jpg?time=1s&height=360`), 200)
    }
  },

  async delete(uid) {
    await client.stream.delete(uid, { account_id })
    await assert.rejects(client.stream.get(uid, { account_id }), Cloudflare.NotFoundError)
  },
}
await commands[command](...args)
