import crypto from "node:crypto";
import { promisify } from "node:util";

const scrypt = promisify(crypto.scrypt);

export function newId(bytes = 9) {
  return crypto.randomBytes(bytes).toString("base64url");
}

export function sha256(s) {
  return crypto.createHash("sha256").update(s).digest("hex");
}

export async function hashPassword(password) {
  const salt = crypto.randomBytes(16).toString("hex");
  const key = await scrypt(String(password), salt, 64);
  return `scrypt:${salt}:${key.toString("hex")}`;
}

export async function verifyPassword(password, stored) {
  const [alg, salt, hex] = String(stored || "").split(":");
  if (alg !== "scrypt" || !salt || !hex) return false;
  const key = await scrypt(String(password), salt, 64);
  const want = Buffer.from(hex, "hex");
  return want.length === key.length && crypto.timingSafeEqual(want, key);
}

// Login cookie: "<userId>.<expiresMs>.<passwordStamp>.<hmac>". Changing the password
// changes the stamp, which logs out every other browser.
export function signSession(secret, userId, stamp, days = 30) {
  const exp = Date.now() + days * 86400_000;
  const body = `${userId}.${exp}.${stamp}`;
  return `${body}.${hmac(secret, body)}`;
}

export function readSession(secret, cookie) {
  const parts = String(cookie || "").split(".");
  if (parts.length !== 4) return null;
  const [userId, exp, stamp, sig] = parts;
  const body = `${userId}.${exp}.${stamp}`;
  const want = hmac(secret, body);
  if (sig.length !== want.length || !crypto.timingSafeEqual(Buffer.from(sig), Buffer.from(want))) return null;
  if (!(+exp > Date.now())) return null;
  return { userId, stamp };
}

function hmac(secret, s) {
  return crypto.createHmac("sha256", secret).update(s).digest("base64url");
}

export function parseCookies(header) {
  const out = {};
  for (const part of String(header || "").split(";")) {
    const i = part.indexOf("=");
    if (i > 0) out[part.slice(0, i).trim()] = decodeURIComponent(part.slice(i + 1).trim());
  }
  return out;
}

// Short code typed or bundled into the Windows download to link a device: no 0/O/1/I.
export function pairingCode() {
  const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  let s = "";
  for (const b of crypto.randomBytes(8)) s += alphabet[b % alphabet.length];
  return `${s.slice(0, 4)}-${s.slice(4)}`;
}
