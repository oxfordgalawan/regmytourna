type Bucket = { count: number; resetAt: number };

const store = new Map<string, Bucket>();

/** In-memory sliding window (per server instance). Prefer Redis for strict global limits. */
export function rateLimit(
  key: string,
  limit: number,
  windowMs: number
): { ok: true } | { ok: false; retryAfterSec: number } {
  const now = Date.now();
  const bucket = store.get(key);
  if (!bucket || now >= bucket.resetAt) {
    store.set(key, { count: 1, resetAt: now + windowMs });
    return { ok: true };
  }
  if (bucket.count >= limit) {
    return { ok: false, retryAfterSec: Math.max(1, Math.ceil((bucket.resetAt - now) / 1000)) };
  }
  bucket.count += 1;
  return { ok: true };
}

export function rateLimitMessage(retryAfterSec: number): string {
  return `Too many attempts. Please wait ${retryAfterSec} seconds and try again.`;
}