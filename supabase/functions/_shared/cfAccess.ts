// supabase/functions/_shared/cfAccess.ts
// Verifies Cloudflare Access signed JWTs (`Cf-Access-Jwt-Assertion`) using Web Crypto.

export type CfAccessResult =
  | { ok: true; email: string }
  | { ok: false; status: 401 | 403 | 500; error: string }

interface JwksResponse {
  keys?: Array<JsonWebKey & { kid?: string; kty?: string; use?: string; alg?: string }>
}

const JWKS_CACHE_TTL_MS = 10 * 60 * 1000
const CLOCK_SKEW_SECONDS = 30

let cachedJwks: { teamDomain: string; fetchedAt: number; keys: Map<string, CryptoKey> } | null = null

function base64UrlToBytes(input: string): Uint8Array<ArrayBuffer> {
  const normalized = input.replace(/-/g, "+").replace(/_/g, "/")
  const padded = normalized + "=".repeat((4 - (normalized.length % 4)) % 4)
  const binary = atob(padded)
  const buffer = new ArrayBuffer(binary.length)
  const bytes = new Uint8Array(buffer)
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i)
  }
  return bytes
}

function decodeJwtPart<T>(part: string): T | null {
  try {
    const json = new TextDecoder().decode(base64UrlToBytes(part))
    const parsed = JSON.parse(json)
    return parsed && typeof parsed === "object" ? (parsed as T) : null
  } catch {
    return null
  }
}

function normalizeTeamDomain(raw: string): string {
  return raw
    .trim()
    .replace(/^https?:\/\//i, "")
    .replace(/\/+$/, "")
    .toLowerCase()
}

function parseAllowedEmails(raw?: string): Set<string> | null {
  if (!raw) return null
  const list = raw
    .split(",")
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean)
  return list.length > 0 ? new Set(list) : null
}

async function fetchJwksKeys(teamDomain: string): Promise<Map<string, CryptoKey>> {
  const url = `https://${teamDomain}/cdn-cgi/access/certs`
  const res = await fetch(url, {
    method: "GET",
    redirect: "manual",
    signal: AbortSignal.timeout(5000),
  })
  if (!res.ok) {
    throw new Error(`JWKS fetch failed (${res.status})`)
  }
  const data = (await res.json()) as JwksResponse
  const keys = new Map<string, CryptoKey>()
  for (const jwk of data.keys ?? []) {
    if (!jwk.kid || jwk.kty !== "RSA") continue
    try {
      const cryptoKey = await crypto.subtle.importKey(
        "jwk",
        jwk,
        { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
        false,
        ["verify"]
      )
      keys.set(jwk.kid, cryptoKey)
    } catch {
      // Skip unsupported JWK entries
    }
  }
  cachedJwks = { teamDomain, fetchedAt: Date.now(), keys }
  return keys
}

async function getSigningKey(teamDomain: string, kid: string): Promise<CryptoKey | null> {
  const now = Date.now()
  const isFresh =
    cachedJwks &&
    cachedJwks.teamDomain === teamDomain &&
    now - cachedJwks.fetchedAt < JWKS_CACHE_TTL_MS

  if (isFresh) {
    const hit = cachedJwks!.keys.get(kid)
    if (hit) return hit
  }

  const keys = await fetchJwksKeys(teamDomain)
  return keys.get(kid) ?? null
}

export async function verifyCfAccessJwt(
  token: string,
  teamDomainRaw: string,
  expectedAud: string,
  allowedEmailsRaw?: string
): Promise<CfAccessResult> {
  const teamDomain = normalizeTeamDomain(teamDomainRaw)
  const aud = expectedAud.trim()
  if (!teamDomain || !aud) {
    return { ok: false, status: 500, error: "Server configuration error" }
  }

  const parts = token.trim().split(".")
  if (parts.length !== 3) {
    return { ok: false, status: 401, error: "Invalid Cloudflare Access token" }
  }

  const [headerB64, payloadB64, sigB64] = parts
  const header = decodeJwtPart<{ alg?: unknown; kid?: unknown }>(headerB64)
  if (!header || header.alg !== "RS256" || typeof header.kid !== "string" || !header.kid) {
    return { ok: false, status: 401, error: "Invalid Cloudflare Access token" }
  }

  const payload = decodeJwtPart<{
    iss?: unknown
    aud?: unknown
    exp?: unknown
    nbf?: unknown
    email?: unknown
  }>(payloadB64)
  if (!payload) {
    return { ok: false, status: 401, error: "Invalid Cloudflare Access token" }
  }

  const expectedIss = `https://${teamDomain}`
  const iss = typeof payload.iss === "string" ? payload.iss.replace(/\/+$/, "").toLowerCase() : ""
  if (iss !== expectedIss) {
    return { ok: false, status: 401, error: "Invalid token issuer" }
  }

  const audMatch =
    typeof payload.aud === "string"
      ? payload.aud === aud
      : Array.isArray(payload.aud)
      ? payload.aud.includes(aud)
      : false
  if (!audMatch) {
    return { ok: false, status: 401, error: "Invalid token audience" }
  }

  const nowSec = Math.floor(Date.now() / 1000)
  if (typeof payload.exp !== "number" || payload.exp + CLOCK_SKEW_SECONDS <= nowSec) {
    return { ok: false, status: 401, error: "Expired Cloudflare Access token" }
  }
  if (typeof payload.nbf === "number" && payload.nbf - CLOCK_SKEW_SECONDS > nowSec) {
    return { ok: false, status: 401, error: "Token not yet valid" }
  }

  let key: CryptoKey | null = null
  try {
    key = await getSigningKey(teamDomain, header.kid)
  } catch (err) {
    console.error("[admin-api] Failed to load CF Access JWKS:", err)
    return { ok: false, status: 401, error: "Unable to verify Cloudflare Access token" }
  }
  if (!key) {
    return { ok: false, status: 401, error: "Unknown token signing key" }
  }

  let validSig = false
  try {
    const signingInput = new TextEncoder().encode(`${headerB64}.${payloadB64}`)
    validSig = await crypto.subtle.verify(
      "RSASSA-PKCS1-v1_5",
      key,
      base64UrlToBytes(sigB64),
      signingInput
    )
  } catch {
    validSig = false
  }
  if (!validSig) {
    return { ok: false, status: 401, error: "Invalid token signature" }
  }

  const email = typeof payload.email === "string" ? payload.email.trim().toLowerCase() : ""
  if (!email) {
    return { ok: false, status: 401, error: "Token missing email claim" }
  }

  const allowedEmails = parseAllowedEmails(allowedEmailsRaw)
  if (allowedEmails && !allowedEmails.has(email)) {
    return { ok: false, status: 403, error: "Forbidden" }
  }

  return { ok: true, email }
}
