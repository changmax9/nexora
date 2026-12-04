import { useMemo, useState } from 'react';
import type { Messages } from '../i18n';
import { extractAppName, formatBytes } from '../lib/format';
import type { ConnectionEntry } from '../types';

interface ConnectionsViewProps {
  running: boolean;
  connections: ConnectionEntry[];
  uploadTotal: number;
  downloadTotal: number;
  paused: boolean;
  t: Messages;
  onTogglePause: () => void;
  onCloseConnection: (id: string) => void;
  onCloseMany: (ids: string[]) => void;
}

export function ConnectionsView({
  running,
  connections,
  uploadTotal,
  downloadTotal,
  paused,
  t,
  onTogglePause,
  onCloseConnection,
  onCloseMany,
}: ConnectionsViewProps) {
  const [query, setQuery] = useState('');
  const [selectedApp, setSelectedApp] = useState<string>('ALL');

  const appBuckets = useMemo(() => {
    const map = new Map<string, { count: number; bytes: number }>();
    for (const c of connections) {
      const app = extractAppName(c.metadata?.process, c.metadata?.processPath);
      const prev = map.get(app) ?? { count: 0, bytes: 0 };
      prev.count += 1;
      prev.bytes += (c.upload ?? 0) + (c.download ?? 0);
      map.set(app, prev);
    }
    return Array.from(map.entries())
      .map(([name, info]) => ({ name, ...info }))
      .sort((a, b) => b.bytes - a.bytes || b.count - a.count);
  }, [connections]);

  const filtered = useMemo(() => {
    const needle = query.trim().toLowerCase();
    return connections
      .filter(c => {
        const app = extractAppName(c.metadata?.process, c.metadata?.processPath);
        if (selectedApp !== 'ALL' && app !== selectedApp) return false;
        if (!needle) return true;
        const host = c.metadata?.host || c.metadata?.destinationIP || '';
        const rule = `${c.rule ?? ''} ${c.rulePayload ?? ''}`;
        const chain = (c.chains ?? []).join(' ');
        return (
          app.toLowerCase().includes(needle) ||
          host.toLowerCase().includes(needle) ||
          rule.toLowerCase().includes(needle) ||
          chain.toLowerCase().includes(needle)
        );
      })
      .sort((a, b) => (b.download ?? 0) + (b.upload ?? 0) - ((a.download ?? 0) + (a.upload ?? 0)));
  }, [connections, query, selectedApp]);

  if (!running) {
    return (
      <div className="view-stack">
        <p className="view-lead">{t.connectionsSubtitle}</p>
        <section className="glass-card empty-state">{t.startCoreForConnections}</section>
      </div>
    );
  }

  return (
    <div className="view-stack">
      <p className="view-lead">{t.connectionsSubtitle}</p>

      <section className="glass-card">
        <div className="traffic-row" style={{ marginBottom: 14 }}>
          <div className="traffic-stat">
            <div className="meta-label">{t.activeConnections}</div>
            <div className="traffic-stat-value">{connections.length}</div>
          </div>
          <div className="traffic-stat">
            <div className="meta-label">{t.upload}</div>
            <div className="traffic-stat-value">{formatBytes(uploadTotal)}</div>
          </div>
          <div className="traffic-stat">
            <div className="meta-label">{t.download}</div>
            <div className="traffic-stat-value">{formatBytes(downloadTotal)}</div>
          </div>
        </div>

        <div className="search-bar" style={{ marginBottom: 12 }}>
          <div className="search-field">
            <input
              type="text"
              className="input"
              aria-label={t.searchConnections}
              placeholder={t.searchConnections}
              value={query}
              onChange={e => setQuery(e.target.value)}
            />
            {query && (
              <button
                type="button"
                className="btn btn-sm btn-ghost search-clear"
                onClick={() => setQuery('')}
              >
                {t.clearSearch}
              </button>
            )}
          </div>
          <button type="button" className="btn" onClick={onTogglePause}>
            {paused ? t.resumeUpdates : t.pauseUpdates}
          </button>
          <button
            type="button"
            className="btn btn-danger"
            disabled={filtered.length === 0}
            onClick={() => onCloseMany(filtered.map(c => c.id))}
          >
            {t.closeAllVisible}
          </button>
        </div>

        <div className="group-tabs" aria-label={t.colApp}>
          <button
            type="button"
            className="chip"
            aria-pressed={selectedApp === 'ALL'}
            onClick={() => setSelectedApp('ALL')}
          >
            {t.allApps} ({connections.length})
          </button>
          {appBuckets.slice(0, 12).map(app => (
            <button
              key={app.name}
              type="button"
              className="chip"
              aria-pressed={selectedApp === app.name}
              title={`${app.name} · ${formatBytes(app.bytes)}`}
              onClick={() => setSelectedApp(app.name)}
            >
              {app.name} ({app.count})
            </button>
          ))}
        </div>
      </section>

      <section className="glass-card">
        {filtered.length === 0 ? (
          <div className="empty-state">{t.noConnections}</div>
        ) : (
          <div className="table-wrap">
            <table className="data-table">
              <thead>
                <tr>
                  <th>{t.colApp}</th>
                  <th>{t.colHost}</th>
                  <th>{t.colRule}</th>
                  <th>{t.colChain}</th>
                  <th>{t.colTraffic}</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {filtered.slice(0, 150).map(conn => {
                  const app = extractAppName(conn.metadata?.process, conn.metadata?.processPath);
                  const host = conn.metadata?.host || conn.metadata?.destinationIP || '—';
                  const port = conn.metadata?.destinationPort;
                  const destination = port ? `${host}:${port}` : host;
                  const rule = conn.rulePayload
                    ? `${conn.rule ?? ''}(${conn.rulePayload})`
                    : conn.rule || '—';
                  const chain = (conn.chains ?? []).slice().reverse().join(' → ') || '—';
                  return (
                    <tr key={conn.id}>
                      <td className="cell-truncate" title={conn.metadata?.processPath || app}>
                        <strong>{app}</strong>
                      </td>
                      <td className="cell-truncate mono selectable" title={destination}>
                        {destination}
                      </td>
                      <td className="cell-truncate" title={rule}>
                        {rule}
                      </td>
                      <td className="cell-truncate" title={chain}>
                        <span className="badge">{chain}</span>
                      </td>
                      <td className="mono" style={{ whiteSpace: 'nowrap' }}>
                        ↑ {formatBytes(conn.upload)} · ↓ {formatBytes(conn.download)}
                      </td>
                      <td style={{ textAlign: 'right' }}>
                        <button
                          type="button"
                          className="btn btn-sm btn-ghost"
                          onClick={() => onCloseConnection(conn.id)}
                        >
                          {t.closeConnection}
                        </button>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </div>
  );
}
