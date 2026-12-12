// rak-backup-drop: the one place nightly encrypted database dumps are written to.
// Write-only by design: PUT adds a new object and never overwrites one; nothing reads, lists
// contents or deletes through this Worker. GET /status returns names, sizes and times only.
// R2's lifecycle rule (README) expires daily/ after 35 days; monthly/ is kept.
const KEY = /^(daily|monthly)\/[a-z0-9-]+-db-\d{4}-\d{2}-\d{2}T\d{4}Z\.sql\.gz\.enc$/;
const MIN = 2048;
const MAX = 95 * 1024 * 1024; // under the 100 MB request body limit of the Workers Free plan

// The Worker holds only the SHA-256 of the bearer token (var UPLOAD_TOKEN_SHA256), never the token.
async function authorised(request, wantHex) {
  if (!/^[0-9a-f]{64}$/.test(wantHex ?? "")) return false;
  const header = request.headers.get("authorization") ?? "";
  if (!header.startsWith("Bearer ")) return false;
  const got = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(header.slice(7))));
  const want = new Uint8Array(wantHex.match(/../g).map((h) => parseInt(h, 16)));
  return crypto.subtle.timingSafeEqual(got, want);
}

const json = (body, status = 200) =>
  new Response(JSON.stringify(body, null, 1), { status, headers: { "content-type": "application/json" } });

export default {
  async fetch(request, env) {
    if (!(await authorised(request, env.UPLOAD_TOKEN_SHA256))) return json({ error: "unauthorised" }, 401);
    const url = new URL(request.url);
    let key;
    try {
      key = decodeURIComponent(url.pathname.slice(1));
    } catch {
      return json({ error: "bad key" }, 400);
    }

    if (request.method === "PUT") {
      if (!KEY.test(key)) return json({ error: "bad key" }, 400);
      const length = Number(request.headers.get("content-length") ?? 0);
      if (!(length >= MIN && length <= MAX)) return json({ error: `size ${length} outside ${MIN}..${MAX}` }, 400);
      const sha256 = request.headers.get("x-content-sha256") ?? "";
      if (!/^[0-9a-f]{64}$/.test(sha256)) return json({ error: "x-content-sha256 required" }, 400);
      let object;
      try {
        object = await env.BUCKET.put(key, request.body, {
          onlyIf: { etagDoesNotMatch: "*" },
          sha256,
          customMetadata: { sha256 },
        });
      } catch (error) {
        return json({ error: `not stored: ${error.message}` }, 422);
      }
      if (!object) {
        // A retried upload of the same bytes is a success; anything else under that key is refused.
        const existing = await env.BUCKET.head(key);
        if (existing?.customMetadata?.sha256 === sha256) {
          return json({ key, size: existing.size, uploaded: existing.uploaded, already: true }, 200);
        }
        return json({ error: "exists" }, 409);
      }
      return json({ key: object.key, size: object.size, uploaded: object.uploaded }, 201);
    }

    if (request.method === "GET" && url.pathname === "/status") {
      const latest = {};
      for (const prefix of ["daily/", "monthly/"]) {
        let cursor;
        do {
          const page = await env.BUCKET.list({ prefix, cursor });
          for (const o of page.objects) {
            const db = o.key.slice(prefix.length).split("-db-")[0];
            const id = `${prefix}${db}`;
            latest[id] ??= { count: 0 };
            latest[id].count++;
            if (!latest[id].key || o.key > latest[id].key) {
              Object.assign(latest[id], { key: o.key, size: o.size, uploaded: o.uploaded });
            }
          }
          cursor = page.truncated ? page.cursor : undefined;
        } while (cursor);
      }
      return json(latest);
    }

    return json({ error: "not found" }, 404);
  },
};
