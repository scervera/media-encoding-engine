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
  const signature = decodeBase64url(match[2]!)
  for (const secret of secrets) {
    const key = await crypto.subtle.importKey("raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["verify"])
    if (await crypto.subtle.verify("HMAC", key, signature, encoder.encode(`${video}.${run}.${match[1]}`))) return true
  }
  return false
}

/** A public signing key as stored at keys/{kid}.json. */
export interface SigningKey {
  tenant_id: string
  jwk: JsonWebKey
}

/**
 * Checks a Stream-style RS256 JWT and returns the uid it grants and the tenant whose key
 * signed it.
 */
export async function verifyJwt(
  jwt: string,
  findKey: (kid: string) => Promise<SigningKey | null>,
  now = Date.now(),
): Promise<{ uid: string; tenant: string } | null> {
  try {
    const [head, body, signature] = jwt.split(".") as [string, string, string]
    const parse = (part: string) => JSON.parse(new TextDecoder().decode(decodeBase64url(part))) as Record<string, unknown>
    const header = parse(head)
    const claims = parse(body)
    const kid = header.kid ?? claims.kid
    if (header.alg !== "RS256" || typeof kid !== "string" || !/^[\w-]{1,128}$/.test(kid)) return null
    const key = await findKey(kid)
    if (!key) return null
    const algorithm = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }
    const { kty, n, e } = key.jwk
    const publicKey = await crypto.subtle.importKey("jwk", { kty, n, e } as JsonWebKey, algorithm, false, ["verify"])
    const signed = encoder.encode(`${head}.${body}`)
    if (!(await crypto.subtle.verify(algorithm, publicKey, decodeBase64url(signature), signed))) return null
    const seconds = now / 1000
    if (typeof claims.exp !== "number" || claims.exp <= seconds) return null
    if (claims.nbf !== undefined && !(typeof claims.nbf === "number" && claims.nbf <= seconds)) return null
    return typeof claims.sub === "string" ? { uid: claims.sub, tenant: key.tenant_id } : null
  } catch {
    return null // not a JWT
  }
}
