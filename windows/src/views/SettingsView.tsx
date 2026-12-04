import type { Messages } from '../i18n';
import { APP_VERSION } from '../lib/announcements';
import { DEFAULT_PREFS } from '../lib/prefs';
import type { AccentKey, ThemeMode, UserPrefs } from '../types';
import { CheckIcon } from '../components/Icons';
import { LanguageSelector } from '../components/LanguageSelector';

interface SettingsViewProps {
  prefs: UserPrefs;
  checkingAnnouncement: boolean;
  announcementEmptyNote: boolean;
  t: Messages;
  onUpdatePrefs: (patch: Partial<UserPrefs>) => void;
  onCheckAnnouncement: () => void;
  onQuit: () => void;
}

const ACCENTS: Array<{ key: AccentKey; color: string; label: string }> = [
  { key: 'ocean', color: '#2476e2', label: 'Ocean' },
  { key: 'rose', color: '#d24a76', label: 'Rose' },
  { key: 'indigo', color: '#5e5ce6', label: 'Indigo' },
  { key: 'mint', color: '#149472', label: 'Mint' },
  { key: 'amber', color: '#ce7612', label: 'Amber' },
  { key: 'graphite', color: '#5e6876', label: 'Graphite' },
];

export function SettingsView({
  prefs,
  checkingAnnouncement,
  announcementEmptyNote,
  t,
  onUpdatePrefs,
  onCheckAnnouncement,
  onQuit,
}: SettingsViewProps) {
  const themes: Array<{ id: ThemeMode; label: string }> = [
    { id: 'system', label: t.themeSystem },
    { id: 'light', label: t.themeLight },
    { id: 'dark', label: t.themeDark },
  ];

  return (
    <div className="view-stack">
      <p className="view-lead">{t.settingsSubtitle}</p>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.appearanceSection}</h2>
          <button
            type="button"
            className="btn btn-sm"
            onClick={() =>
              onUpdatePrefs({
                blurStrength: DEFAULT_PREFS.blurStrength,
                reduceTransparency: false,
                reduceMotion: false,
              })
            }
          >
            {t.resetGlass}
          </button>
        </div>

        <div className="setting-row">
          <div>
            <strong>{t.themeLabel}</strong>
          </div>
          <div className="segmented" role="group" aria-label={t.themeLabel}>
            {themes.map(item => (
              <button
                key={item.id}
                type="button"
                className="segmented-btn"
                aria-pressed={prefs.theme === item.id}
                onClick={() => onUpdatePrefs({ theme: item.id })}
              >
                {item.label}
              </button>
            ))}
          </div>
        </div>

        <div className="setting-row">
          <div>
            <strong>{t.accentLabel}</strong>
          </div>
          <div className="swatch-row" role="group" aria-label={t.accentLabel}>
            {ACCENTS.map(a => (
              <button
                key={a.key}
                type="button"
                className="swatch"
                style={{ background: a.color }}
                aria-label={a.label}
                aria-pressed={prefs.accent === a.key}
                title={a.label}
                onClick={() => onUpdatePrefs({ accent: a.key })}
              >
                {prefs.accent === a.key && <CheckIcon size={14} />}
              </button>
            ))}
          </div>
        </div>

        <div className="setting-row" style={{ flexDirection: 'column', alignItems: 'stretch' }}>
          <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
            <strong>{t.blurStrengthLabel}</strong>
            <span className="mono">{Math.round(prefs.blurStrength * 100)}%</span>
          </div>
          <div className="range-row">
            <input
              type="range"
              min={0}
              max={100}
              value={Math.round(prefs.blurStrength * 100)}
              aria-label={t.blurStrengthLabel}
              disabled={prefs.reduceTransparency}
              onChange={e => onUpdatePrefs({ blurStrength: Number(e.target.value) / 100 })}
            />
          </div>
          <span className="meta-label">{t.blurHint}</span>
        </div>

        <div className="setting-row">
          <div>
            <strong>{t.reduceMotionLabel}</strong>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={prefs.reduceMotion}
            aria-label={t.reduceMotionLabel}
            className="toggle"
            onClick={() => onUpdatePrefs({ reduceMotion: !prefs.reduceMotion })}
          >
            <span className="toggle-thumb" />
          </button>
        </div>

        <div className="setting-row">
          <div>
            <strong>{t.reduceTransparencyLabel}</strong>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={prefs.reduceTransparency}
            aria-label={t.reduceTransparencyLabel}
            className="toggle"
            onClick={() => onUpdatePrefs({ reduceTransparency: !prefs.reduceTransparency })}
          >
            <span className="toggle-thumb" />
          </button>
        </div>
      </section>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.languageSection}</h2>
        </div>
        <div className="setting-row">
          <div>
            <strong>{t.languageLabel}</strong>
          </div>
          <LanguageSelector
            value={prefs.language}
            onChange={language => onUpdatePrefs({ language })}
            t={t}
          />
        </div>
      </section>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.latencySection}</h2>
        </div>
        <div className="form-grid-2">
          <div>
            <label className="field-label" htmlFor="delay-url-input">
              {t.delayUrlLabel}
            </label>
            <input
              id="delay-url-input"
              type="url"
              className="input mono"
              value={prefs.delayUrl}
              onChange={e => onUpdatePrefs({ delayUrl: e.target.value })}
            />
          </div>
          <div>
            <label className="field-label" htmlFor="delay-timeout-input">
              {t.delayTimeoutLabel}
            </label>
            <input
              id="delay-timeout-input"
              type="number"
              min={500}
              max={30000}
              step={500}
              className="input mono"
              value={prefs.delayTimeout}
              onChange={e => {
                const n = Number.parseInt(e.target.value, 10);
                if (!Number.isNaN(n)) {
                  onUpdatePrefs({ delayTimeout: Math.min(30000, Math.max(500, n)) });
                }
              }}
            />
          </div>
        </div>
      </section>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.announcementsSection}</h2>
          <button
            type="button"
            className="btn btn-sm"
            disabled={checkingAnnouncement}
            onClick={onCheckAnnouncement}
          >
            {t.checkAnnouncement}
          </button>
        </div>
        {announcementEmptyNote && (
          <p className="card-subtitle" style={{ marginTop: 0 }}>
            {t.noActiveAnnouncement}
          </p>
        )}
      </section>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.aboutSection}</h2>
          <button type="button" className="btn btn-sm btn-danger" onClick={onQuit}>
            {t.quitNexora}
          </button>
        </div>
        <div className="meta-grid" style={{ marginBottom: 12 }}>
          <div className="meta-box">
            <div className="meta-label">{t.versionLabel}</div>
            <div className="meta-value mono">Nexora {APP_VERSION} (Windows x64)</div>
          </div>
          <div className="meta-box">
            <div className="meta-label">{t.engineLabel}</div>
            <div className="meta-value">Mihomo (Tauri v2)</div>
          </div>
        </div>
        <div className="meta-box">
          <div className="meta-label">{t.legalNotice}</div>
          <p className="card-subtitle" style={{ marginTop: 4 }}>
            {t.legalBody}
          </p>
        </div>
      </section>
    </div>
  );
}
