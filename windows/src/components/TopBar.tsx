import type { Messages } from '../i18n';
import type { AppSection, AppStatus } from '../types';
import { PowerIcon, QuickEditIcon } from './Icons';

interface TopBarProps {
  section: AppSection;
  status: AppStatus;
  busyCore: boolean;
  t: Messages;
  onToggleCore: () => void;
  onQuickEdit: () => void;
}

const TITLE_KEYS: Record<AppSection, keyof Messages> = {
  dashboard: 'navDashboard',
  diagnostics: 'diagnosticsTitle',
  proxies: 'proxiesTitle',
  routing: 'routingTitle',
  profiles: 'profilesTitle',
  connections: 'connectionsTitle',
  settings: 'settingsTitle',
};

export function TopBar({
  section,
  status,
  busyCore,
  t,
  onToggleCore,
  onQuickEdit,
}: TopBarProps) {
  const activeProfile = status.profiles.find(p => p.active);
  const coreLabel = busyCore
    ? status.running
      ? t.stopping
      : t.starting
    : status.running
      ? t.stopCore
      : t.startCore;

  return (
    <header className="topbar">
      <div className="topbar-title-group">
        <h1 className="page-title">{t[TITLE_KEYS[section]]}</h1>
        <span className={`badge ${status.running ? 'badge-green' : ''}`}>
          <span className={`status-dot ${status.running ? 'running' : ''}`} />
          {status.running ? t.coreRunning : t.coreStopped}
        </span>
        {activeProfile && (
          <span className="badge" title={activeProfile.name}>
            {activeProfile.name}
          </span>
        )}
      </div>
      <div className="topbar-actions">
        <button
          type="button"
          className="toolbar-square-btn"
          data-active={status.running ? 'true' : 'false'}
          disabled={busyCore}
          aria-label={`${t.coreStatus}: ${coreLabel}`}
          title={`${t.coreStatus} — ${coreLabel}`}
          onClick={onToggleCore}
        >
          <span className="toolbar-square-face">
            <PowerIcon size={17} />
          </span>
        </button>
        <button
          type="button"
          className="toolbar-square-btn"
          aria-label={t.quickEdit}
          title={t.quickEdit}
          onClick={onQuickEdit}
        >
          <span className="toolbar-square-face">
            <QuickEditIcon size={16} />
          </span>
        </button>
      </div>
    </header>
  );
}
