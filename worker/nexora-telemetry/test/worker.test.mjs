import assert from "node:assert/strict";
import test from "node:test";
import { createWorker, extractAppVersionFromUserAgent, utcDayString } from "../src/index.mjs";

function createMockDB() {
  const telemetry = new Map();
  const feedHits = new Map();

  return {
    telemetry,
    feedHits,
    prepare(sql) {
      let params = [];
      return {
        bind(...args) {
          params = args;
          return this;
        },
        async run() {
          if (sql.includes("INSERT INTO daily_telemetry")) {
            const [day, appVersion, osMajor, arch, tunEnabled] = params;
            const key = `${day}|${appVersion}|${osMajor}|${arch}|${tunEnabled}`;
            const existing = telemetry.get(key) || {
              day,
              app_version: appVersion,
              os_major: osMajor,
              arch,
              tun_enabled: tunEnabled,
              pings: 0,
            };
            existing.pings += 1;
            telemetry.set(key, existing);
          } else if (sql.includes("INSERT INTO daily_feed_hits")) {
            const [day, feed, appVersion] = params;
            const key = `${day}|${feed}|${appVersion}`;
            const existing = feedHits.get(key) || {
              day,
              feed,
              app_version: appVersion,
              hits: 0,
            };
            existing.hits += 1;
            feedHits.set(key, existing);
          } else if (sql.includes("DELETE FROM daily_telemetry")) {
            const [cutoff] = params;
            for (const [k, v] of telemetry.entries()) {
              if (v.day < cutoff) telemetry.delete(k);
            }
          } else if (sql.includes("DELETE FROM daily_feed_hits")) {
            const [cutoff] = params;
            for (const [k, v] of feedHits.entries()) {
              if (v.day < cutoff) feedHits.delete(k);
            }
          }
          return { success: true };
        },
        async all() {
          const [since] = params;
          if (sql.includes("FROM daily_telemetry")) {
            return {
              results: Array.from(telemetry.values()).filter((r) => r.day >= since),
            };
          }
          if (sql.includes("FROM daily_feed_hits")) {
            return {
              results: Array.from(feedHits.values()).filter((r) => r.day >= since),
            };
          }
          return { results: [] };
        },
      };
    },
  };
}

function createContext() {
  const pending = [];
  return {
    waitUntil(promise) {
      pending.push(promise);
    },
    async flush() {
      await Promise.all(pending);
    },
  };
}

test("extractAppVersionFromUserAgent parses Nexora version safely", () => {
  assert.equal(extractAppVersionFromUserAgent("Nexora/1.3.0"), "1.3.0");
  assert.equal(extractAppVersionFromUserAgent("Nexora/1030000 Sparkle/2.10.1"), "1030000");
  assert.equal(extractAppVersionFromUserAgent("curl/8.7.1"), "unknown");
  assert.equal(extractAppVersionFromUserAgent(null), "unknown");
});

test("telemetry ingest accepts valid anonymous payloads and rejects unexpected fields", async () => {
  const db = createMockDB();
  const env = { DB: db, STATS_API_TOKEN: "test-secret-token-123" };
  const worker = createWorker();
  const ctx = createContext();

  const okRes = await worker.fetch(
    new Request("https://telemetry.example.test/v1/telemetry", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        appVersion: "1.3.0",
        osMajor: "15",
        arch: "arm64",
        tunEnabled: true,
      }),
    }),
    env,
    ctx
  );
  assert.equal(okRes.status, 204);

  // Rejects extra personal/unknown field
  const badFieldRes = await worker.fetch(
    new Request("https://telemetry.example.test/v1/telemetry", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        appVersion: "1.3.0",
        osMajor: "15",
        arch: "arm64",
        tunEnabled: true,
        deviceId: "should-never-be-accepted",
      }),
    }),
    env,
    ctx
  );
  assert.equal(badFieldRes.status, 400);

  // Rejects oversized payload
  const bigRes = await worker.fetch(
    new Request("https://telemetry.example.test/v1/telemetry", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ appVersion: "1.3.0", pad: "a".repeat(600) }),
    }),
    env,
    ctx
  );
  assert.equal(bigRes.status, 413);
});

test("stats endpoint enforces Bearer token and returns aggregated counts", async () => {
  const db = createMockDB();
  const env = { DB: db, STATS_API_TOKEN: "super-secret-token" };
  const worker = createWorker(async (url) => {
    if (String(url).includes("appcast.xml")) {
      return new Response("<rss/>", { status: 200, headers: { "Content-Type": "application/xml" } });
    }
    return new Response('{"schemaVersion":1,"announcement":null}', {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  });
  const ctx = createContext();

  // Unauthorized without token
  const unauth = await worker.fetch(new Request("https://telemetry.example.test/v1/stats"), env, ctx);
  assert.equal(unauth.status, 401);

  // Wrong token
  const wrong = await worker.fetch(
    new Request("https://telemetry.example.test/v1/stats", {
      headers: { Authorization: "Bearer wrong-token" },
    }),
    env,
    ctx
  );
  assert.equal(wrong.status, 401);

  // Record 2 telemetry pings + 1 appcast + 1 announcement
  for (const tunEnabled of [true, false]) {
    const res = await worker.fetch(
      new Request("https://telemetry.example.test/v1/telemetry", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ appVersion: "1.3.0", osMajor: "26", arch: "arm64", tunEnabled }),
      }),
      env,
      ctx
    );
    assert.equal(res.status, 204);
  }
  const appcast = await worker.fetch(
    new Request("https://telemetry.example.test/appcast.xml", {
      headers: { "User-Agent": "Nexora/1.3.0 Sparkle/2.10.1" },
    }),
    env,
    ctx
  );
  assert.equal(appcast.status, 200);
  assert.equal(await appcast.text(), "<rss/>");

  const announce = await worker.fetch(
    new Request("https://telemetry.example.test/announcement.json", {
      headers: { "User-Agent": "Nexora/1.3.0" },
    }),
    env,
    ctx
  );
  assert.equal(announce.status, 200);
  await ctx.flush();

  const statsRes = await worker.fetch(
    new Request("https://telemetry.example.test/v1/stats?days=7", {
      headers: { Authorization: "Bearer super-secret-token" },
    }),
    env,
    ctx
  );
  assert.equal(statsRes.status, 200);
  const stats = await statsRes.json();
  assert.equal(stats.totals.telemetryPings, 2);
  assert.equal(stats.totals.tunEnabledPings, 1);
  assert.equal(stats.totals.appcastHits, 1);
  assert.equal(stats.totals.announcementHits, 1);
  assert.deepEqual(stats.byVersion, [{ appVersion: "1.3.0", pings: 2 }]);
  assert.deepEqual(stats.byOSMajor, [{ osMajor: "26", pings: 2 }]);
  assert.deepEqual(stats.byArch, [{ arch: "arm64", pings: 2 }]);
  assert.equal(stats.byDay[0].day, utcDayString());
});

test("scheduled handler prunes rows older than 90 days", async () => {
  const db = createMockDB();
  db.telemetry.set("old", {
    day: "2020-01-01",
    app_version: "1.0.0",
    os_major: "15",
    arch: "arm64",
    tun_enabled: 0,
    pings: 5,
  });
  db.telemetry.set("recent", {
    day: utcDayString(),
    app_version: "1.3.0",
    os_major: "26",
    arch: "arm64",
    tun_enabled: 1,
    pings: 2,
  });
  const env = { DB: db, STATS_API_TOKEN: "secret" };
  const worker = createWorker();
  const ctx = createContext();
  await worker.scheduled({}, env, ctx);
  await ctx.flush();

  assert.equal(db.telemetry.has("old"), false);
  assert.equal(db.telemetry.has("recent"), true);
});
