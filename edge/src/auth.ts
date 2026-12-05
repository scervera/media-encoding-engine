const encoder = new TextEncoder()

function decodeBase64url(text: string): Uint8Array<ArrayBuffer> {
  const binary = atob(text.replace(/-/g, "+").replace(/_/g, "/"))
  return Uint8Array.from(binary, (c) => c.charCodeAt(0))
}

/**
 * Checks a native playback token, "<expiry>.<signature>", as Playback::Token in the API
 * mints it. Two secrets are active while one is being replaced.
 */
export async function validToken(token: string, video: string, run: string, secrets: string[], now = Date.now()): Promise<boolean> {
  const match = /^(\d{1,12})\.([\w-]{43})$/.exec(token)
  if (!match || Number(match[1]) * 1000 <= now) return false
  return signedBy(secrets, decodeBase64url(match[2]!), encoder.encode(`${video}.${run}.${match[1]}`))
}

async function signedBy(secrets: string[], signature: ArrayBufferView, data: ArrayBufferView): Promise<boolean> {
  for (const secret of secrets) {
    const key = await crypto.subtle.importKey("raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["verify"])
    if (await crypto.subtle.verify("HMAC", key, signature, data)) return true
  }
  return false
}

/** A public signing key as stored at keys/{kid}.json. */
export interface SigningKey {
  tenant_id: string
  jwk: JsonWebKey
}

/**
 * Checks a Stream-style JWT and returns the uid it grants. It is signed either with a
 * tenant's key (RS256), which is good for that tenant's videos only, or by the engine
 * (HS256, Playback::Token.mint_jwt in the API).
 */
export async function verifyJwt(
  jwt: string,
  findKey: (kid: string) => Promise<SigningKey | null>,
  secrets: string[],
  now = Date.now(),
): Promise<{ uid: string; tenant: string | null } | null> {
  try {
    const [head, body, signature] = jwt.split(".") as [string, string, string]
    const parse = (part: string) => JSON.parse(new TextDecoder().decode(decodeBase64url(part))) as Record<string, unknown>
    const header = parse(head)
    const claims = parse(body)
    const signed = encoder.encode(`${head}.${body}`)
    let tenant: string | null = null
    if (header.alg === "HS256") {
      if (!(await signedBy(secrets, decodeBase64url(signature), signed))) return null
    } else {
      const kid = header.kid ?? claims.kid
      if (header.alg !== "RS256" || typeof kid !== "string" || !/^[\w-]{1,128}$/.test(kid)) return null
      const key = await findKey(kid)
      if (!key) return null
      const algorithm = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }
      const { kty, n, e } = key.jwk
      const publicKey = await crypto.subtle.importKey("jwk", { kty, n, e } as JsonWebKey, algorithm, false, ["verify"])
      if (!(await crypto.subtle.verify(algorithm, publicKey, decodeBase64url(signature), signed))) return null
      tenant = key.tenant_id
    }
    // Cloudflare's own tokens carry these numbers as text.
    const seconds = now / 1000
    if (!(Number(claims.exp) > seconds)) return null
    if (claims.nbf !== undefined && !(Number(claims.nbf) <= seconds)) return null
    // Limits by country or address are not supported, so such a token opens nothing.
    if (claims.accessRules !== undefined) return null
    return typeof claims.sub === "string" ? { uid: claims.sub, tenant } : null
  } catch {
    return null // not a JWT
  }
}
