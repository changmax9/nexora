import { useState, type FormEvent } from 'react';
import type { Messages } from '../i18n';
import type { AppStatus, CompareResult, ProbeOutcome } from '../types';

interface DiagnosticsViewProps {
  status: AppStatus;
  compareUrl: string;
  compareResult: CompareResult | null;
  compareStale: boolean;
  comparing: boolean;
  t: Messages;
  onChangeUrl: (url: string) => void;
  onCompare: (url: string) => void;
  onCancelCompare: () => void;
}

const PRESETS = ['https://www.google.com', 'https://github.com', 'https://cloudflare.com'];

function describeOutcome(outcome: ProbeOutcome, t: Messages): { label: string; cls: string } {
  if (typeof outcome.status === 'number') {
    const ok = outcome.status >= 200 && outcome.status < 400;
    return {
      label: `HTTP ${outcome.status} · ${ok ? t.statusReceived : t.statusRestricted}`,
      cls: ok ? 'badge-green' : 'badge-amber',
    };
  }
  switch (outcome.error) {
    case 'timeout':
      return { label: t.errTimeout, cls: 'badge-red' };
    case 'connection':
      return { label: t.errConnection, cls: 'badge-red' };
    case 'redirect':
      return { label: t.errRedirect, cls: 'badge-amber' };
    case 'inactive':
      return { label: t.errInactive, cls: '' };
    default:
      return { label: t.errRequest, cls: 'badge-red' };
  }
}

export function DiagnosticsView({
  status,
  compareUrl,
  compareResult,
  compareStale,
  comparing,
  t,
  onChangeUrl,
  onCompare,
  onCancelCompare,
}: DiagnosticsViewProps) {
  const [copied, setCopied] = useState(false);

  const handleSubmit = (e: FormEvent) => {
    e.preventDefault();
    if (!compareUrl.trim() || comparing) return;
    onCompare(compareUrl.trim());
  };

  const handleCopy = async () => {
    if (!compareResult) return;
    const directInfo = describeOutcome(compareResult.direct, t).label;
    const nexoraInfo = describeOutcome(compareResult.nexora, t).label;
    const text = [
      `URL: ${compareUrl}`,
      `${t.directRoute}: ${directInfo} (${compareResult.direct.ms} ms)`,
      `${t.nexoraRoute}: ${nexoraInfo} (${compareResult.nexora.ms} ms)`,
      `${t.outboundMode}: ${status.mode}`,
    ].join('\n');
    try {
      await navigator.clipboard.writeText(text);
      setCopied(true);
      setTimeout(() => setCopied(false), 1800);
    } catch {
      // Clipboard unavailable in restricted context.
    }
  };

  const activeProfile = status.profiles.find(p => p.active);

  return (
    <div className="view-stack">
      <p className="view-lead">{t.diagnosticsSubtitle}</p>

      <section className="glass-card">
        <div className="card-header">
          <div>
            <h2 className="card-title">{t.websiteCompareTitle}</h2>
            <p className="card-subtitle">{t.websiteCompareHint}</p>
          </div>
          {compareResult && (
            <button type="button" className="btn btn-sm" onClick={handleCopy}>
              {copied ? t.copied : t.copyResults}
            </button>
          )}
        </div>

        <form onSubmit={handleSubmit} className="search-bar" style={{ marginBottom: 12 }}>
          <div className="search-field">
            <input
              type="text"
              className="input"
              aria-label={t.websiteUrlLabel}
              placeholder={t.websiteUrlPlaceholder}
              value={compareUrl}
              onChange={e => onChangeUrl(e.target.value)}
            />
          </div>
          {comparing ? (
            <button
              key="cancel-compare"
              type="button"
              className="btn btn-danger"
              onClick={e => {
                e.preventDefault();
                e.stopPropagation();
                onCancelCompare();
              }}
            >
              {t.cancelAction}
            </button>
          ) : (
            <button
              key="submit-compare"
              type="submit"
              className="btn btn-primary"
              disabled={!compareUrl.trim()}
            >
              {t.compareAction}
            </button>
          )}
        </form>

        <div className="group-tabs" style={{ marginBottom: 14 }}>
          {PRESETS.map(preset => (
            <button
              key={preset}
              type="button"
              className="chip mono"
              aria-pressed={compareUrl === preset}
              onClick={() => onChangeUrl(preset)}
            >
              {preset.replace(/^https?:\/\//, '')}
            </button>
          ))}
        </div>

        {compareStale && compareResult && (
          <div className="banner banner-warn" style={{ marginBottom: 14 }}>
            <span>{t.staleCompareBanner}</span>
          </div>
        )}

        {comparing && (
          <div className="empty-state" style={{ padding: '20px 0' }}>
            {t.comparing}
          </div>
        )}

        {compareResult && !comparing && (
          <div className="compare-grid">
            {([
              { title: t.directRoute, hint: t.directHint, data: compareResult.direct },
              { title: t.nexoraRoute, hint: t.nexoraHint, data: compareResult.nexora },
            ] as const).map(side => {
              const info = describeOutcome(side.data, t);
              return (
                <div key={side.title} className="compare-box">
                  <div className="card-header" style={{ marginBottom: 4 }}>
                    <strong>{side.title}</strong>
                    <span className={`badge ${info.cls}`}>{info.label}</span>
                  </div>
                  <div className="compare-metric">{side.data.ms} ms</div>
                  <div className="meta-label">{side.hint}</div>
                </div>
              );
            })}
          </div>
        )}
      </section>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.runtimeSnapshot}</h2>
        </div>
        <div className="meta-grid">
          <div className="meta-box">
            <div className="meta-label">{t.coreStatus}</div>
            <div className="meta-value">{status.running ? t.coreRunning : t.coreStopped}</div>
          </div>
          <div className="meta-box">
            <div className="meta-label">{t.activeProfile}</div>
            <div className="meta-value">{activeProfile?.name ?? t.noProfileSelected}</div>
          </div>
          <div className="meta-box">
            <div className="meta-label">{t.mixedPort}</div>
            <div className="meta-value mono">
              {status.mixedPort != null ? `127.0.0.1:${status.mixedPort}` : '—'}
            </div>
          </div>
          <div className="meta-box">
            <div className="meta-label">{t.outboundMode}</div>
            <div className="meta-value">
              {status.mode.toUpperCase()} · {t.systemProxy}: {status.systemProxy ? 'ON' : 'OFF'} ·{' '}
              {t.tunMode}: {status.tun ? 'ON' : 'OFF'}
            </div>
          </div>
        </div>
      </section>
    </div>
  );
}
