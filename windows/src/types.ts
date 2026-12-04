export type OutboundMode = 'rule' | 'global' | 'direct';

export type AppSection =
  | 'dashboard'
  | 'diagnostics'
  | 'proxies'
  | 'routing'
  | 'profiles'
  | 'connections'
  | 'settings';

export type ResolvedLanguage =
  | 'en'
  | 'zh-Hans'
  | 'zh-Hant'
  | 'ja'
  | 'fr'
  | 'ru'
  | 'es'
  | 'pt';

export type AppLanguage = 'system' | ResolvedLanguage;
export type ThemeMode = 'system' | 'light' | 'dark';
export type AccentKey = 'ocean' | 'rose' | 'indigo' | 'mint' | 'amber' | 'graphite';

export interface ProfileSummary {
  id: string;
  name: string;
  active: boolean;
  remote: boolean;
}

export interface AppStatus {
  running: boolean;
  systemProxy: boolean;
  tun: boolean;
  mixedPort: number | null;
  mode: OutboundMode;
  profiles: ProfileSummary[];
  rules: string[];
}

export interface ProxyHistoryItem {
  time?: string;
  delay?: number;
}

export interface ProxyEntry {
  name: string;
  type: string;
  now?: string;
  all?: string[];
  alive?: boolean;
  udp?: boolean;
  history?: ProxyHistoryItem[];
}

export interface ProxiesPayload {
  proxies: Record<string, ProxyEntry>;
}

export interface DelayResult {
  delay?: number;
  message?: string;
}

export interface ConnectionMetadata {
  network?: string;
  type?: string;
  sourceIP?: string;
  destinationIP?: string;
  sourcePort?: string;
  destinationPort?: string;
  host?: string;
  dnsMode?: string;
  process?: string;
  processPath?: string;
  remoteDestination?: string;
}

export interface ConnectionEntry {
  id: string;
  metadata?: ConnectionMetadata;
  upload?: number;
  download?: number;
  start?: string;
  chains?: string[];
  rule?: string;
  rulePayload?: string;
}

export interface ConnectionsPayload {
  downloadTotal?: number;
  uploadTotal?: number;
  connections?: ConnectionEntry[] | null;
}

export interface ProbeOutcome {
  status?: number;
  ms: number;
  error?: 'timeout' | 'redirect' | 'connection' | 'request' | 'inactive' | string;
}

export interface CompareResult {
  direct: ProbeOutcome;
  nexora: ProbeOutcome;
}

export type AnnouncementKind = 'notice' | 'update' | 'warning' | 'maintenance';
export type AnnouncementDisplayPolicy = 'once' | 'daily';

export interface AnnouncementLocalization {
  title?: string;
  body?: string;
  badge?: string;
  actionTitle?: string;
}

export interface Announcement {
  id: string;
  kind?: AnnouncementKind;
  title: string;
  body: string;
  badge?: string | null;
  publishedAt?: string | null;
  startsAt?: string | null;
  expiresAt?: string | null;
  minVersion?: string | null;
  maxVersion?: string | null;
  displayPolicy?: AnnouncementDisplayPolicy;
  actionTitle?: string | null;
  actionURL?: string | null;
  localizations?: Record<string, AnnouncementLocalization> | null;
}

export interface AnnouncementEnvelope {
  schemaVersion: number;
  announcement: Announcement | null;
}

export interface UserPrefs {
  theme: ThemeMode;
  accent: AccentKey;
  blurStrength: number;
  reduceMotion: boolean;
  reduceTransparency: boolean;
  language: AppLanguage;
  delayUrl: string;
  delayTimeout: number;
}
