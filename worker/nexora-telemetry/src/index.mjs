const MAX_TELEMETRY_BYTES = 512;
const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?$/;
const OS_MAJOR_RE = /^\d{2}$/;
const ALLOWED_ARCH = new Set(["arm64", "x86_64"]);
const ALLOWED_TELEMETRY_KEYS = new Set(["appVersion", "osMajor", "arch", "tunEnabled"]);

const UPSTREAM_APPCAST_URL =
  "https://github.com/changmax9/nexora/releases/latest/download/appcast.xml";
const UPSTREAM_ANNOUNCEMENT_URLS = [
  "https://raw.githubusercontent.com/changmax9/nexora/announcements/current.json",
  "https://api.github.com/repos/changmax9/nexora/contents/current.json?ref=announcements",
];

export function utcDayString(date = new Date()) {
  return date.toISOString().slice(0, 10);
}

export function extractAppVersionFromUserAgent(userAgent) {
  if (!userAgent || typeof userAgent !== "string") return "unknown";
  // Matches e.g. "Nexora/1.3.0", "Nexora/1030000 Sparkle/2.10.1"
  const match = userAgent.match(/\bNexora\/([0-9]+(?:\.[0-9]+){0,2}(?:-[0-9A-Za-z.]+)?)/);
  if (!match) return "unknown";
  return match[1].slice(0, 32);
}

export function validateTelemetryPayload(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return { ok: false, error: "Payload must be a JSON object." };
  }
  for (const key of Object.keys(body)) {
    if (!ALLOWED_TELEMETRY_KEYS.has(key)) {
      return { ok: false, error: `Unexpected field: ${key}` };
    }
  }
  const { appVersion, osMajor, arch, tunEnabled } = body;
  if (typeof appVersion !== "string" || appVersion.length > 32 || !SEMVER_RE.test(appVersion)) {
    return { ok: false, error: "Invalid appVersion." };
  }
  if (typeof osMajor !== "string" || !OS_MAJOR_RE.test(osMajor)) {
    return { ok: false, error: "Invalid osMajor." };
  }
  if (typeof arch !== "string" || !ALLOWED_ARCH.has(arch)) {
    return { ok: false, error: "Invalid arch." };
  }
  if (typeof tunEnabled !== "boolean") {
    return { ok: false, error: "Invalid tunEnabled." };
  }
  return {
    ok: true,
    value: {
      appVersion,
      osMajor,
      arch,
      tunEnabled: tunEnabled ? 1 : 0,
    },
  };
}

function constantTimeEqualBuffers(a, b) {
  if (typeof crypto.subtle.timingSafeEqual === "function") {
    return crypto.subtle.timingSafeEqual(a, b);
  }
  const viewA = new Uint8Array(a);
  const viewB = new Uint8Array(b);
  if (viewA.byteLength !== viewB.byteLength) return false;
  let diff = 0;
  for (let i = 0; i < viewA.byteLength; i += 1) {
    diff |= viewA[i] ^ viewB[i];
  }
  return diff === 0;
}

async function verifyBearerToken(authorizationHeader, expectedToken) {
  if (!authorizationHeader || !expectedToken) return false;
  const prefix = "Bearer ";
  if (!authorizationHeader.startsWith(prefix)) return false;
  const provided = authorizationHeader.slice(prefix.length).trim();
  if (!provided) return false;
  const encoder = new TextEncoder();
  const [providedHash, expectedHash] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(provided)),
    crypto.subtle.digest("SHA-256", encoder.encode(expectedToken)),
  ]);
  return constantTimeEqualBuffers(providedHash, expectedHash);
}

async function readBoundedText(request, maxBytes) {
  const contentLength = request.headers.get("content-length");
  if (contentLength !== null) {
    const declared = Number(contentLength);
    if (!Number.isFinite(declared) || declared > maxBytes) {
      return { ok: false, status: 413, error: "Payload too large." };
    }
  }
  if (!request.body) {
    return { ok: false, status: 400, error: "Empty request body." };
  }
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel();
        return { ok: false, status: 413, error: "Payload too large." };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { ok: true, text: new TextDecoder().decode(merged) };
}

async function recordFeedHit(env, feed, appVersion, day) {
  try {
    await env.DB.prepare(
      `INSERT INTO daily_feed_hits (day, feed, app_version, hits)
       VALUES (?1, ?2, ?3, 1)
       ON CONFLICT(day, feed, app_version) DO UPDATE SET hits = hits + 1`
    )
      .bind(day, feed, appVersion)
      .run();
  } catch (error) {
    console.error(
      JSON.stringify({
        message: "feed hit increment failed",
        feed,
        error: error instanceof Error ? error.message : String(error),
      })
    );
  }
}

async function handleAppcastProxy(request, env, ctx, fetcher) {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return Response.json({ error: "Method not allowed" }, { status: 405 });
  }
  const version = extractAppVersionFromUserAgent(request.headers.get("user-agent"));
  const day = utcDayString();
  ctx.waitUntil(recordFeedHit(env, "appcast", version, day));

  const upstream = await fetcher(UPSTREAM_APPCAST_URL, {
    method: request.method,
    headers: { "User-Agent": "Nexora-Edge-Proxy" },
    redirect: "follow",
  });
  if (!upstream.ok) {
    return Response.json({ error: "Upstream appcast unavailable" }, { status: 502 });
  }
  const headers = new Headers();
  headers.set("Content-Type", upstream.headers.get("content-type") || "application/xml; charset=utf-8");
  headers.set("Cache-Control", "public, max-age=180");
  const etag = upstream.headers.get("etag");
  if (etag) headers.set("ETag", etag);
  return new Response(request.method === "HEAD" ? null : upstream.body, {
    status: upstream.status,
    headers,
  });
}

async function handleAnnouncementProxy(request, env, ctx, fetcher) {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return Response.json({ error: "Method not allowed" }, { status: 405 });
  }
  const version = extractAppVersionFromUserAgent(request.headers.get("user-agent"));
  const day = utcDayString();
  ctx.waitUntil(recordFeedHit(env, "announcement", version, day));

  for (const upstreamURL of UPSTREAM_ANNOUNCEMENT_URLS) {
    const reqHeaders = { "User-Agent": "Nexora-Edge-Proxy" };
    if (upstreamURL.includes("api.github.com")) {
      reqHeaders.Accept = "application/vnd.github.raw+json";
    }
    try {
      const upstream = await fetcher(upstreamURL, {
        method: request.method,
        headers: reqHeaders,
        redirect: "follow",
      });
      if (upstream.ok) {
        const headers = new Headers();
        headers.set("Content-Type", "application/json; charset=utf-8");
        headers.set("Cache-Control", "public, max-age=120");
        return new Response(request.method === "HEAD" ? null : upstream.body, {
          status: upstream.status,
          headers,
        });
      }
      // Drain failed upstream body to release the connection cleanly.
      if (upstream.body) {
        await upstream.body.cancel();
      }
    } catch (error) {
      console.error(
        JSON.stringify({
          message: "announcement upstream failed",
          error: error instanceof Error ? error.message : String(error),
        })
      );
    }
  }
  return Response.json({ error: "Upstream announcement unavailable" }, { status: 502 });
}

async function handleTelemetryIngest(request, env) {
  if (request.method !== "POST") {
    return Response.json({ error: "Method not allowed" }, { status: 405 });
  }
  const bounded = await readBoundedText(request, MAX_TELEMETRY_BYTES);
  if (!bounded.ok) {
    return Response.json({ error: bounded.error }, { status: bounded.status });
  }
  let parsed;
  try {
    parsed = JSON.parse(bounded.text);
  } catch {
    return Response.json({ error: "Invalid JSON payload." }, { status: 400 });
  }
  const validated = validateTelemetryPayload(parsed);
  if (!validated.ok) {
    return Response.json({ error: validated.error }, { status: 400 });
  }
  const { appVersion, osMajor, arch, tunEnabled } = validated.value;
  const day = utcDayString();
  await env.DB.prepare(
    `INSERT INTO daily_telemetry (day, app_version, os_major, arch, tun_enabled, pings)
     VALUES (?1, ?2, ?3, ?4, ?5, 1)
     ON CONFLICT(day, app_version, os_major, arch, tun_enabled)
     DO UPDATE SET pings = pings + 1`
  )
    .bind(day, appVersion, osMajor, arch, tunEnabled)
    .run();

  return new Response(null, {
    status: 204,
    headers: { "Cache-Control": "no-store" },
  });
}

async function handleStatsQuery(request, env, url) {
  if (request.method !== "GET") {
    return Response.json({ error: "Method not allowed" }, { status: 405 });
  }
  const authorized = await verifyBearerToken(
    request.headers.get("authorization"),
    env.STATS_API_TOKEN
  );
  if (!authorized) {
    return Response.json(
      { error: "Unauthorized" },
      { status: 401, headers: { "WWW-Authenticate": "Bearer", "Cache-Control": "no-store" } }
    );
  }

  const rawDays = Number.parseInt(url.searchParams.get("days") || "14", 10);
  const days = Number.isFinite(rawDays) ? Math.min(90, Math.max(1, rawDays)) : 14;
  const now = new Date();
  const sinceDate = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() - (days - 1)));
  const since = utcDayString(sinceDate);
  const until = utcDayString(now);

  const [telemetryRes, feedRes] = await Promise.all([
    env.DB.prepare(
      `SELECT day, app_version, os_major, arch, tun_enabled, pings
       FROM daily_telemetry
       WHERE day >= ?1
       ORDER BY day DESC`
    )
      .bind(since)
      .all(),
    env.DB.prepare(
      `SELECT day, feed, app_version, hits
       FROM daily_feed_hits
       WHERE day >= ?1
       ORDER BY day DESC`
    )
      .bind(since)
      .all(),
  ]);

  const byVersionMap = new Map();
  const byOSMap = new Map();
  const byArchMap = new Map();
  const byDayMap = new Map();

  let telemetryPings = 0;
  let tunEnabledPings = 0;
  let appcastHits = 0;
  let announcementHits = 0;

  const ensureDay = (day) => {
    let bucket = byDayMap.get(day);
    if (!bucket) {
      bucket = {
        day,
        pings: 0,
        tunEnabledPings: 0,
        appcastHits: 0,
        announcementHits: 0,
        versions: {},
      };
      byDayMap.set(day, bucket);
    }
    return bucket;
  };

  for (const row of telemetryRes.results || []) {
    const pings = Number(row.pings) || 0;
    telemetryPings += pings;
    if (Number(row.tun_enabled) === 1) tunEnabledPings += pings;

    byVersionMap.set(row.app_version, (byVersionMap.get(row.app_version) || 0) + pings);
    byOSMap.set(row.os_major, (byOSMap.get(row.os_major) || 0) + pings);
    byArchMap.set(row.arch, (byArchMap.get(row.arch) || 0) + pings);

    const dayBucket = ensureDay(row.day);
    dayBucket.pings += pings;
    if (Number(row.tun_enabled) === 1) dayBucket.tunEnabledPings += pings;
    dayBucket.versions[row.app_version] = (dayBucket.versions[row.app_version] || 0) + pings;
  }

  for (const row of feedRes.results || []) {
    const hits = Number(row.hits) || 0;
    const dayBucket = ensureDay(row.day);
    if (row.feed === "appcast") {
      appcastHits += hits;
      dayBucket.appcastHits += hits;
    } else if (row.feed === "announcement") {
      announcementHits += hits;
      dayBucket.announcementHits += hits;
    }
  }

  const sortMap = (map, keyName) =>
    Array.from(map.entries())
      .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
      .map(([key, pings]) => ({ [keyName]: key, pings }));

  const byDay = Array.from(byDayMap.values()).sort((a, b) => b.day.localeCompare(a.day));

  return Response.json(
    {
      range: { days, since, until },
      totals: {
        telemetryPings,
        tunEnabledPings,
        appcastHits,
        announcementHits,
      },
      byVersion: sortMap(byVersionMap, "appVersion"),
      byOSMajor: sortMap(byOSMap, "osMajor"),
      byArch: sortMap(byArchMap, "arch"),
      byDay,
    },
    { headers: { "Cache-Control": "no-store" } }
  );
}

export async function pruneExpiredRows(env, now = new Date()) {
  const cutoffDate = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() - 90));
  const cutoff = utcDayString(cutoffDate);
  await Promise.all([
    env.DB.prepare("DELETE FROM daily_telemetry WHERE day < ?1").bind(cutoff).run(),
    env.DB.prepare("DELETE FROM daily_feed_hits WHERE day < ?1").bind(cutoff).run(),
  ]);
  return cutoff;
}

export function createWorker(fetcher = fetch) {
  return {
    async fetch(request, env, ctx) {
      const url = new URL(request.url);
      try {
        switch (url.pathname) {
          case "/health":
            return Response.json(
              { ok: true, service: "nexora-telemetry" },
              { headers: { "Cache-Control": "no-store" } }
            );
          case "/appcast.xml":
            return await handleAppcastProxy(request, env, ctx, fetcher);
          case "/announcement.json":
            return await handleAnnouncementProxy(request, env, ctx, fetcher);
          case "/v1/telemetry":
            return await handleTelemetryIngest(request, env);
          case "/v1/stats":
            return await handleStatsQuery(request, env, url);
          default:
            return Response.json({ error: "Not found" }, { status: 404 });
        }
      } catch (error) {
        console.error(
          JSON.stringify({
            message: "unhandled worker error",
            path: url.pathname,
            error: error instanceof Error ? error.message : String(error),
          })
        );
        return Response.json({ error: "Internal server error" }, { status: 500 });
      }
    },

    async scheduled(_controller, env, ctx) {
      ctx.waitUntil(
        pruneExpiredRows(env).then((cutoff) => {
          console.log(JSON.stringify({ message: "pruned expired telemetry rows", cutoff }));
        })
      );
    },
  };
}

export default createWorker();
