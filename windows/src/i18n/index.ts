import type { AppLanguage, ResolvedLanguage } from '../types';
import type { Messages } from './types';
import { en } from './en';
import { es } from './es';
import { fr } from './fr';
import { ja } from './ja';
import { pt } from './pt';
import { ru } from './ru';
import { zhHans } from './zhHans';
import { zhHant } from './zhHant';

export type { Messages, MessageKey } from './types';

export const BUNDLES: Record<ResolvedLanguage, Messages> = {
  en,
  'zh-Hans': zhHans,
  'zh-Hant': zhHant,
  ja,
  fr,
  ru,
  es,
  pt,
};

export interface LanguageOption {
  code: AppLanguage;
  nativeLabel: string;
}

export const LANGUAGE_OPTIONS: LanguageOption[] = [
  { code: 'system', nativeLabel: '' },
  { code: 'en', nativeLabel: 'English' },
  { code: 'zh-Hans', nativeLabel: '简体中文' },
  { code: 'zh-Hant', nativeLabel: '繁體中文' },
  { code: 'ja', nativeLabel: '日本語' },
  { code: 'fr', nativeLabel: 'Français' },
  { code: 'ru', nativeLabel: 'Русский' },
  { code: 'es', nativeLabel: 'Español' },
  { code: 'pt', nativeLabel: 'Português' },
];

export function resolveLanguage(selected: AppLanguage): ResolvedLanguage {
  if (selected !== 'system') return selected;
  const raw = (typeof navigator !== 'undefined' ? navigator.language : 'en').toLowerCase();
  const base = raw.split(/[-_]/)[0];
  if (base === 'zh') {
    if (raw.includes('tw') || raw.includes('hk') || raw.includes('mo') || raw.includes('hant')) {
      return 'zh-Hant';
    }
    return 'zh-Hans';
  }
  if (base === 'ja') return 'ja';
  if (base === 'fr') return 'fr';
  if (base === 'ru') return 'ru';
  if (base === 'es') return 'es';
  if (base === 'pt') return 'pt';
  return 'en';
}

export function getMessages(selected: AppLanguage): { lang: ResolvedLanguage; t: Messages } {
  const lang = resolveLanguage(selected);
  return { lang, t: BUNDLES[lang] };
}
