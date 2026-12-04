import type { Announcement, AnnouncementKind, ResolvedLanguage } from '../types';

export const APP_VERSION = '1.2.0';
const DISMISS_KEY = 'nexora.windows.announcement.dismissed.v1';

interface DismissMap {
  [id: string]: { policy: 'once' | 'daily'; day: string };
}

function parseVersion(raw: string): number[] {
  const clean = raw.trim().replace(/^[vV]/, '');
  return clean.split('.').map(part => {
    const match = part.match(/^\d+/);
    return match ? Number.parseInt(match[0], 10) : 0;
  });
}

export function compareVersions(a: string, b: string): number {
  const pa = parseVersion(a);
  const pb = parseVersion(b);
  const len = Math.max(pa.length, pb.length);
  for (let i = 0; i < len; i += 1) {
    const diff = (pa[i] ?? 0) - (pb[i] ?? 0);
    if (diff !== 0) return diff;
  }
  return 0;
}

export function validateActionUrl(raw?: string | null): string | null {
  const trimmed = raw?.trim();
  if (!trimmed || /\s/.test(trimmed)) return null;
  try {
    const url = new URL(trimmed);
    if (url.protocol !== 'https:' || !url.hostname || url.username || url.password) {
      return null;
    }
    return url.toString();
  } catch {
    return null;
  }
}

export function isAnnouncementActive(item: Announcement | null, now = new Date()): boolean {
  if (!item) return false;
  if (!item.id?.trim() || !item.title?.trim() || !item.body?.trim()) return false;
  if (item.startsAt) {
    const starts = Date.parse(item.startsAt);
    if (!Number.isNaN(starts) && now.getTime() < starts) return false;
  }
  if (item.expiresAt) {
    const expires = Date.parse(item.expiresAt);
    if (!Number.isNaN(expires) && now.getTime() >= expires) return false;
  }
  if (item.minVersion?.trim() && compareVersions(APP_VERSION, item.minVersion) < 0) {
    return false;
  }
  if (item.maxVersion?.trim() && compareVersions(APP_VERSION, item.maxVersion) > 0) {
    return false;
  }
  return true;
}

export function resolveAnnouncementText(item: Announcement, lang: ResolvedLanguage) {
  const base = lang.split('-')[0];
  const exact = item.localizations?.[lang];
  const fallback = item.localizations?.[base];
  const pick = (field: 'title' | 'body' | 'badge' | 'actionTitle') =>
    exact?.[field]?.trim() || fallback?.[field]?.trim() || undefined;
  const kind: AnnouncementKind =
    item.kind === 'update' || item.kind === 'warning' || item.kind === 'maintenance'
      ? item.kind
      : 'notice';
  return {
    kind,
    title: pick('title') ?? item.title,
    body: pick('body') ?? item.body,
    badge: pick('badge') ?? item.badge?.trim() ?? null,
    actionTitle: pick('actionTitle') ?? item.actionTitle?.trim() ?? null,
    actionUrl: validateActionUrl(item.actionURL),
  };
}

function todayStamp(): string {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(
    d.getDate(),
  ).padStart(2, '0')}`;
}

function readDismissed(): DismissMap {
  try {
    const raw = localStorage.getItem(DISMISS_KEY);
    return raw ? (JSON.parse(raw) as DismissMap) : {};
  } catch {
    return {};
  }
}

export function shouldAutoShowAnnouncement(item: Announcement): boolean {
  const record = readDismissed()[item.id];
  if (!record) return true;
  if ((item.displayPolicy ?? 'once') === 'daily') {
    return record.day !== todayStamp();
  }
  return false;
}

export function markAnnouncementDismissed(item: Announcement): void {
  const map = readDismissed();
  map[item.id] = {
    policy: item.displayPolicy === 'daily' ? 'daily' : 'once',
    day: todayStamp(),
  };
  try {
    localStorage.setItem(DISMISS_KEY, JSON.stringify(map));
  } catch {
    // Ignore storage errors.
  }
}
