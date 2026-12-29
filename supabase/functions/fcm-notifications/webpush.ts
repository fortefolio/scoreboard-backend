/**
 * Pure Web Crypto (crypto.subtle) Web Push sender implementing:
 *  - RFC 8291: Message Encryption for Web Push (aes128gcm content encoding)
 *  - RFC 8292: Voluntary Application Server Identification (VAPID ES256 JWT)
 *
 * Avoids Node's `crypto.ECDH`, which is unimplemented in Supabase Edge Runtime (Deno 2.1).
 */

export interface WebPushSubscription {
  endpoint: string;
  keys: {
    p256dh: string;
    auth: string;
  };
}

export interface VapidConfig {
  publicKey: string;
  privateKey: string;
  subject: string;
}

export interface WebPushResult {
  ok: boolean;
  invalidToken?: boolean;
  statusCode?: number;
  error?: string;
}

const enc = new TextEncoder();

function base64UrlToBytes(b64url: string): Uint8Array {
  const b64 = b64url.replace(/-/g, "+").replace(/_/g, "/");
  const pad = b64.length % 4 === 0 ? "" : "=".repeat(4 - (b64.length % 4));
  const binary = atob(b64 + pad);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

function bytesToBase64Url(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function concatBytes(...arrays: Uint8Array[]): Uint8Array {
  const total = arrays.reduce((sum, a) => sum + a.byteLength, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const a of arrays) {
    out.set(a, offset);
    offset += a.byteLength;
  }
  return out;
}

async function hkdf(
  salt: Uint8Array,
  ikm: Uint8Array,
  info: Uint8Array,
  length: number
): Promise<Uint8Array> {
  const prkKey = await crypto.subtle.importKey(
    "raw",
    salt,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const prk = new Uint8Array(await crypto.subtle.sign("HMAC", prkKey, ikm));

  const expandKey = await crypto.subtle.importKey(
    "raw",
    prk,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const t = new Uint8Array(
    await crypto.subtle.sign("HMAC", expandKey, concatBytes(info, new Uint8Array([1])))
  );
  return t.slice(0, length);
}

/**
 * Encrypts a UTF-8 payload using RFC 8291 `aes128gcm` content encoding.
 */
export async function encryptWebPushPayload(
  subscription: WebPushSubscription,
  payload: string
): Promise<Uint8Array> {
  const uaPublicBytes = base64UrlToBytes(subscription.keys.p256dh);
  const authSecret = base64UrlToBytes(subscription.keys.auth);

  const uaPublicKey = await crypto.subtle.importKey(
    "raw",
    uaPublicBytes,
    { name: "ECDH", namedCurve: "P-256" },
    false,
    []
  );

  const asKeyPair = await crypto.subtle.generateKey(
    { name: "ECDH", namedCurve: "P-256" },
    true,
    ["deriveBits"]
  );

  const asPublicBytes = new Uint8Array(
    await crypto.subtle.exportKey("raw", asKeyPair.publicKey)
  );

  const sharedSecret = new Uint8Array(
    await crypto.subtle.deriveBits(
      { name: "ECDH", public: uaPublicKey },
      asKeyPair.privateKey,
      256
    )
  );

  const salt = crypto.getRandomValues(new Uint8Array(16));

  // RFC 8291 Section 3.3: IKM = HKDF(salt=auth_secret, ikm=ecdh_secret, info="WebPush: info\0" || ua_public || as_public, L=32)
  const keyInfo = concatBytes(enc.encode("WebPush: info\0"), uaPublicBytes, asPublicBytes);
  const ikm = await hkdf(authSecret, sharedSecret, keyInfo, 32);

  // RFC 8188 Section 2.2: CEK and NONCE
  const cek = await hkdf(salt, ikm, enc.encode("Content-Encoding: aes128gcm\0"), 16);
  const nonce = await hkdf(salt, ikm, enc.encode("Content-Encoding: nonce\0"), 12);

  const aesKey = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);

  // Pad with single 0x02 delimiter byte (final record)
  const plaintext = concatBytes(enc.encode(payload), new Uint8Array([0x02]));
  const ciphertext = new Uint8Array(
    await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, aesKey, plaintext)
  );

  // RFC 8188 header: salt (16) || rs (4, uint32be=4096) || idlen (1) || keyid (65)
  const rs = new Uint8Array(4);
  new DataView(rs.buffer).setUint32(0, 4096, false);
  const header = concatBytes(salt, rs, new Uint8Array([asPublicBytes.byteLength]), asPublicBytes);

  return concatBytes(header, ciphertext);
}

/**
 * Creates a VAPID Authorization header (`vapid t=<jwt>, k=<pub>`) per RFC 8292.
 */
export async function createVapidAuthHeader(
  endpoint: string,
  vapid: VapidConfig,
  nowSeconds = Math.floor(Date.now() / 1000)
): Promise<string> {
  const pubBytes = base64UrlToBytes(vapid.publicKey);
  if (pubBytes.length !== 65 || pubBytes[0] !== 0x04) {
    throw new Error("Invalid VAPID_PUBLIC_KEY format (expected 65-byte uncompressed P-256 point)");
  }
  const x = bytesToBase64Url(pubBytes.slice(1, 33));
  const y = bytesToBase64Url(pubBytes.slice(33, 65));

  const jwk: JsonWebKey = {
    kty: "EC",
    crv: "P-256",
    x,
    y,
    d: vapid.privateKey,
  };

  const privateKey = await crypto.subtle.importKey(
    "jwk",
    jwk,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"]
  );

  const aud = new URL(endpoint).origin;
  const headerB64 = bytesToBase64Url(enc.encode(JSON.stringify({ typ: "JWT", alg: "ES256" })));
  const claimsB64 = bytesToBase64Url(
    enc.encode(
      JSON.stringify({
        aud,
        exp: nowSeconds + 12 * 3600,
        sub: vapid.subject,
      })
    )
  );

  const unsigned = `${headerB64}.${claimsB64}`;
  // Web Crypto ECDSA returns raw R||S (64 bytes), which is exactly what JWS ES256 requires
  const sig = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      privateKey,
      enc.encode(unsigned)
    )
  );

  return `vapid t=${unsigned}.${bytesToBase64Url(sig)}, k=${vapid.publicKey}`;
}

const EXACT_PUSH_HOSTS = new Set([
  "fcm.googleapis.com",
  "updates.push.services.mozilla.com",
]);

const SUFFIX_PUSH_HOSTS = [
  "push.services.mozilla.com",
  "push.apple.com",
  "notify.windows.com",
];

const IPV4_LITERAL_RE = /^\d{1,3}(?:\.\d{1,3}){3}$/;
const MAX_ERROR_BODY_BYTES = 512;

export function isAllowedWebPushEndpoint(rawEndpoint: string): boolean {
  let parsed: URL;
  try {
    parsed = new URL(rawEndpoint);
  } catch {
    return false;
  }

  if (parsed.protocol !== "https:") return false;
  if (parsed.username || parsed.password) return false;
  if (parsed.port && parsed.port !== "443") return false;

  const host = parsed.hostname.toLowerCase().replace(/\.+$/, "");
  if (!host) return false;
  if (host.startsWith("[") || host.includes(":") || IPV4_LITERAL_RE.test(host)) {
    return false;
  }

  if (EXACT_PUSH_HOSTS.has(host)) return true;
  return SUFFIX_PUSH_HOSTS.some(
    (domain) => host === domain || host.endsWith(`.${domain}`)
  );
}

async function readBoundedErrorDetail(res: Response): Promise<string> {
  try {
    if (res.body && typeof res.body.getReader === "function") {
      const reader = res.body.getReader();
      const chunks: Uint8Array[] = [];
      let total = 0;
      while (total < MAX_ERROR_BODY_BYTES) {
        const { done, value } = await reader.read();
        if (done) break;
        const remaining = MAX_ERROR_BODY_BYTES - total;
        const slice = value.byteLength > remaining ? value.subarray(0, remaining) : value;
        chunks.push(slice);
        total += slice.byteLength;
      }
      await reader.cancel().catch(() => {});
      const merged = new Uint8Array(total);
      let offset = 0;
      for (const chunk of chunks) {
        merged.set(chunk, offset);
        offset += chunk.byteLength;
      }
      return new TextDecoder().decode(merged);
    }
    return (await res.text()).slice(0, MAX_ERROR_BODY_BYTES);
  } catch {
    return "";
  }
}

export async function sendWebPushNotification(
  subscriptionJson: string,
  payload: string,
  vapid: VapidConfig,
  fetchFn: typeof fetch = fetch
): Promise<WebPushResult> {
  try {
    const sub: WebPushSubscription = JSON.parse(subscriptionJson);
    if (!sub?.endpoint || !sub?.keys?.p256dh || !sub?.keys?.auth) {
      return {
        ok: false,
        invalidToken: true,
        error: "WebPush error (invalid subscription payload)",
      };
    }

    if (!isAllowedWebPushEndpoint(sub.endpoint)) {
      return {
        ok: false,
        invalidToken: true,
        error: "WebPush error (disallowed endpoint)",
      };
    }

    const [body, authorization] = await Promise.all([
      encryptWebPushPayload(sub, payload),
      createVapidAuthHeader(sub.endpoint, vapid),
    ]);

    const res = await fetchFn(sub.endpoint, {
      method: "POST",
      headers: {
        Authorization: authorization,
        "Content-Encoding": "aes128gcm",
        "Content-Type": "application/octet-stream",
        TTL: "86400",
        Urgency: "high",
      },
      body,
      redirect: "error",
      signal: AbortSignal.timeout(5000),
    });

    if (res.ok) {
      await res.body?.cancel().catch(() => {});
      return { ok: true, statusCode: res.status };
    }

    const detail = await readBoundedErrorDetail(res);
    return {
      ok: false,
      statusCode: res.status,
      invalidToken: res.status === 404 || res.status === 410,
      error: `WebPush error (${res.status}): ${detail || res.statusText}`,
    };
  } catch (err: any) {
    return {
      ok: false,
      error: `WebPush error (unknown): ${err?.message ?? String(err)}`,
    };
  }
}
