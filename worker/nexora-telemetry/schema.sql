-- Nexora Anonymous Telemetry & Feed Proxy Schema (Cloudflare D1 / SQLite)
-- Privacy invariant: ONLY daily aggregate counters are stored.
-- No IP addresses, device IDs, hardware UUIDs, usernames, or subscription data ever exist in this database.

CREATE TABLE IF NOT EXISTS daily_telemetry (
  day TEXT NOT NULL,
  app_version TEXT NOT NULL,
  os_major TEXT NOT NULL,
  arch TEXT NOT NULL,
  tun_enabled INTEGER NOT NULL,
  pings INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (day, app_version, os_major, arch, tun_enabled)
);

CREATE TABLE IF NOT EXISTS daily_feed_hits (
  day TEXT NOT NULL,
  feed TEXT NOT NULL,
  app_version TEXT NOT NULL,
  hits INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (day, feed, app_version)
);
