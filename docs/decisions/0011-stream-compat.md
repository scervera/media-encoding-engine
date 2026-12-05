# 0011. The Stream-compatible API

**Status:** accepted, M7. Refines D2 and D3.

## Decision

- Only the four calls in the [inventory](../stream-inventory.md) exist, plus the webhook.
  Responses are tested against Cloudflare's published schema, and `scripts/compat-test.sh`
  makes the calls with Cloudflare's own SDK.
- **Tokens from `POST .../token` are HS256 JWTs**, signed with the playback secrets. The plan
  said RS256, but then the engine would have to keep a private key. Clients treat the token as
  opaque. Tokens IGLESIUM signs itself stay RS256, checked with the imported public key.
- **A token with `accessRules` opens nothing.** Ignoring the rules would let in people they
  were meant to keep out.
- Only the public half of an imported key is stored. The key is read from standard input, so
  it does not end up in the shell's history.
- Error code 10011 is never sent: IGLESIUM reads it as "account quota reached".
