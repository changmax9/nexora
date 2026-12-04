import type { Messages } from '../i18n';
import { formatBytes, formatSpeed } from '../lib/format';
import type { AppSection, AppStatus, OutboundMode } from '../types';
import { CheckIcon, PowerIcon } from '../components/Icons';

export interface TrafficStats {
  upSpeed: number;
  downSpeed: number;
  upTotal: number;
  downTotal: number;
  activeCount: number;
}

interface DashboardViewProps {
  status: AppStatus;
  traffic: TrafficStats;
  busyAction: string | null;
  t: Messages;
  onToggleCore: () => void;
  onToggleProxy: (enabled: boolean) => void;
  onToggleTun: (enabled: boolean) => void;
  onChangeMode: (mode: OutboundMode) => void;
  onNavigate: (section: AppSection) => void;
}

export function DashboardView({
  status,
  traffic,
  busyAction,
  t,
  onToggleCore,
  onToggleProxy,
  onToggleTun,
  onChangeMode,
  onNavigate,
}: DashboardViewProps) {
  const activeProfile = status.profiles.find(p => p.active);
  const coreBusy = busyAction === 'core';
  const proxyBusy = busyAction === 'proxy';
  const tunBusy = busyAction === 'tun';
  const modeBusy = busyAction === 'mode';

  const modes: Array<{ id: OutboundMode; label: string; desc: string }> = [
    { id: 'rule', label: t.modeRule, desc: t.modeRuleDesc },
    { id: 'global', label: t.modeGlobal, desc: t.modeGlobalDesc },
    { id: 'direct', label: t.modeDirect, desc: t.modeDirectDesc },
  ];

  return (
    <div className="view-stack">
      <div className="dashboard-grid">
        <section className={`glass-card interactive core-hero ${status.running ? 'selected-accent' : ''}`}>
          <div className="core-status-row">
            <div>
              <h2 className="card-title">{t.coreStatus}</h2>
              <p className="card-subtitle">
                {status.running ? t.coreRunning : t.coreStopped}
              </p>
            </div>
            <button
              type="button"
              className={`btn ${status.running ? 'btn-danger' : 'btn-primary'}`}
              disabled={coreBusy || (!status.running && !activeProfile)}
              onClick={onToggleCore}
            >
              <PowerIcon size={15} />
              {coreBusy
                ? status.running
                  ? t.stopping
                  : t.starting
                : status.running
                  ? t.stopCore
                  : t.startCore}
            </button>
          </div>
          <div className="meta-grid">
            <div className="meta-box">
              <div className="meta-label">{t.activeProfile}</div>
              <div className="meta-value" title={activeProfile?.name ?? t.noProfileSelected}>
                {activeProfile?.name ?? t.noProfileSelected}
              </div>
            </div>
            <div className="meta-box">
              <div className="meta-label">{t.mixedPort}</div>
              <div className="meta-value mono">
                {status.mixedPort != null ? `127.0.0.1:${status.mixedPort}` : '—'}
              </div>
            </div>
          </div>
        </section>

        <div className="dashboard-toggles">
          <section className="glass-card interactive toggle-card">
            <div>
              <h2 className="card-title">{t.systemProxy}</h2>
              <p className="card-subtitle">{t.systemProxyHint}</p>
            </div>
            <button
              type="button"
              role="switch"
              aria-checked={status.systemProxy}
              aria-label={t.systemProxy}
              className="toggle"
              disabled={proxyBusy || (!status.running && !status.systemProxy)}
              onClick={() => onToggleProxy(!status.systemProxy)}
            >
              <span className="toggle-thumb" />
            </button>
          </section>

          <section className="glass-card interactive toggle-card">
            <div>
              <h2 className="card-title">{t.tunMode}</h2>
              <p className="card-subtitle">{t.tunModeHint}</p>
            </div>
            <button
              type="button"
              role="switch"
              aria-checked={status.tun}
              aria-label={t.tunMode}
              className="toggle"
              disabled={tunBusy}
              onClick={() => onToggleTun(!status.tun)}
            >
              <span className="toggle-thumb" />
            </button>
          </section>
        </div>

        <section className="glass-card interactive mode-card">
          <div className="card-header">
            <h2 className="card-title">{t.outboundMode}</h2>
          </div>
          <div className="mode-list" role="radiogroup" aria-label={t.outboundMode}>
            {modes.map(item => {
              const selected = status.mode === item.id;
              return (
                <button
                  key={item.id}
                  type="button"
                  role="radio"
                  aria-checked={selected}
                  disabled={modeBusy}
                  className="mode-row"
                  onClick={() => {
                    if (!selected) onChangeMode(item.id);
                  }}
                >
                  <div>
                    <div className="mode-row-title">{item.label}</div>
                    <div className="mode-row-desc">{item.desc}</div>
                  </div>
                  {selected && <CheckIcon style={{ color: 'var(--accent-solid)' }} />}
                </button>
              );
            })}
          </div>
        </section>
      </div>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.networkSpeed}</h2>
          <div className="quick-links">
            <button type="button" className="btn btn-sm" onClick={() => onNavigate('proxies')}>
              {t.openProxies}
            </button>
            <button type="button" className="btn btn-sm" onClick={() => onNavigate('diagnostics')}>
              {t.openDiagnostics}
            </button>
            <button type="button" className="btn btn-sm" onClick={() => onNavigate('profiles')}>
              {t.openProfiles}
            </button>
          </div>
        </div>
        <div className="traffic-row">
          <div className="traffic-stat">
            <div className="meta-label">{t.upload}</div>
            <div className="traffic-stat-value">{formatSpeed(traffic.upSpeed)}</div>
            <div className="meta-label">{formatBytes(traffic.upTotal)}</div>
          </div>
          <div className="traffic-stat">
            <div className="meta-label">{t.download}</div>
            <div className="traffic-stat-value">{formatSpeed(traffic.downSpeed)}</div>
            <div className="meta-label">{formatBytes(traffic.downTotal)}</div>
          </div>
          <div className="traffic-stat">
            <div className="meta-label">{t.activeConnections}</div>
            <div className="traffic-stat-value">{status.running ? traffic.activeCount : 0}</div>
            <div className="meta-label">
              {status.rules.length} {t.customRulesCount}
            </div>
          </div>
        </div>
      </section>
    </div>
  );
}
