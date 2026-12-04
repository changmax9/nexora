import type { Messages } from '../i18n';
import type { AppSection } from '../types';
import {
  BrandIcon,
  ConnectionsIcon,
  DashboardIcon,
  DiagnosticsIcon,
  MegaphoneIcon,
  ProfilesIcon,
  ProxiesIcon,
  RoutingIcon,
  SettingsIcon,
} from './Icons';

interface RailProps {
  section: AppSection;
  onSelect: (section: AppSection) => void;
  t: Messages;
  hasAnnouncement: boolean;
  onOpenAnnouncement: () => void;
}

const ITEMS: Array<{
  id: AppSection;
  key: keyof Messages;
  Icon: typeof DashboardIcon;
}> = [
  { id: 'dashboard', key: 'navDashboard', Icon: DashboardIcon },
  { id: 'diagnostics', key: 'navDiagnostics', Icon: DiagnosticsIcon },
  { id: 'proxies', key: 'navProxies', Icon: ProxiesIcon },
  { id: 'routing', key: 'navRouting', Icon: RoutingIcon },
  { id: 'profiles', key: 'navProfiles', Icon: ProfilesIcon },
  { id: 'connections', key: 'navConnections', Icon: ConnectionsIcon },
  { id: 'settings', key: 'navSettings', Icon: SettingsIcon },
];

export function Rail({
  section,
  onSelect,
  t,
  hasAnnouncement,
  onOpenAnnouncement,
}: RailProps) {
  return (
    <aside className="rail" aria-label="Primary Navigation">
      <div className="rail-brand" title="Nexora">
        <BrandIcon />
      </div>
      <nav className="rail-nav">
        {ITEMS.map(({ id, key, Icon }) => {
          const label = t[key];
          return (
            <button
              key={id}
              type="button"
              className="rail-btn"
              aria-label={label}
              aria-current={section === id ? 'page' : undefined}
              title={label}
              onClick={() => onSelect(id)}
            >
              <Icon size={19} />
            </button>
          );
        })}
      </nav>
      {hasAnnouncement && (
        <button
          type="button"
          className="rail-btn"
          aria-label={t.checkAnnouncement}
          title={t.checkAnnouncement}
          onClick={onOpenAnnouncement}
        >
          <MegaphoneIcon size={18} />
          <span className="rail-dot" aria-hidden="true" />
        </button>
      )}
    </aside>
  );
}
