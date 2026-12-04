import type { AccentKey, AppLanguage, ThemeMode, UserPrefs } from '../types';

const STORAGE_KEY = 'nexora.windows.prefs.v1';

export const DEFAULT_PREFS: UserPrefs = {
  theme: 'system',
  accent: 'ocean',
  blurStrength: 0.78,
  reduceMotion: false,
  reduceTransparency: false,
  language: 'system',
  delayUrl: 'https://www.gstatic.com/generate_204',
  delayTimeout: 5000,
};

const VALID_THEMES: ThemeMode[] = ['system', 'light', 'dark'];
const VALID_ACCENTS: AccentKey[] = ['ocean', 'rose', 'indigo', 'mint', 'amber', 'graphite'];
const VALID_LANGS: AppLanguage[] = [
  'system',
  'en',
  'zh-Hans',
  'zh-Hant',
  'ja',
  'fr',
  'ru',
  'es',
  'pt',
];

export function loadPrefs(): UserPrefs {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (!raw) return DEFAULT_PREFS;
    const parsed = JSON.parse(raw) as Partial<UserPrefs>;
    const blur =
      typeof parsed.blurStrength === 'number' && Number.isFinite(parsed.blurStrength)
        ? Math.min(1, Math.max(0, parsed.blurStrength))
        : DEFAULT_PREFS.blurStrength;
    const timeout =
      typeof parsed.delayTimeout === 'number' && Number.isFinite(parsed.delayTimeout)
        ? Math.min(30000, Math.max(500, Math.round(parsed.delayTimeout)))
        : DEFAULT_PREFS.delayTimeout;
    return {
      theme: VALID_THEMES.includes(parsed.theme as ThemeMode)
        ? (parsed.theme as ThemeMode)
        : DEFAULT_PREFS.theme,
      accent: VALID_ACCENTS.includes(parsed.accent as AccentKey)
        ? (parsed.accent as AccentKey)
        : DEFAULT_PREFS.accent,
      blurStrength: blur,
      reduceMotion: Boolean(parsed.reduceMotion),
      reduceTransparency: Boolean(parsed.reduceTransparency),
      language: VALID_LANGS.includes(parsed.language as AppLanguage)
        ? (parsed.language as AppLanguage)
        : DEFAULT_PREFS.language,
      delayUrl:
        typeof parsed.delayUrl === 'string' && parsed.delayUrl.trim()
          ? parsed.delayUrl.trim()
          : DEFAULT_PREFS.delayUrl,
      delayTimeout: timeout,
    };
  } catch {
    return DEFAULT_PREFS;
  }
}

export function savePrefs(prefs: UserPrefs): void {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(prefs));
  } catch {
    // Ignore storage quota errors in restricted WebView environments.
  }
}
