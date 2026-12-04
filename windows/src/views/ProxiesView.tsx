import { useMemo, useState } from 'react';
import type { Messages } from '../i18n';
import { delayTone, formatDelay } from '../lib/format';
import type { ProxyEntry } from '../types';
import { CheckIcon } from '../components/Icons';

interface ProxiesViewProps {
  running: boolean;
  proxies: Record<string, ProxyEntry>;
  delays: Record<string, number | null>;
  testingNodes: Record<string, boolean>;
  t: Messages;
  onSelectNode: (group: string, name: string) => void;
  onTestNode: (name: string) => void;
  onTestGroup: (names: string[]) => void;
  onRefresh: () => void;
}

const GROUP_TYPES = new Set(['selector', 'select', 'urltest', 'fallback', 'loadbalance', 'relay']);

export function ProxiesView({
  running,
  proxies,
  delays,
  testingNodes,
  t,
  onSelectNode,
  onTestNode,
  onTestGroup,
  onRefresh,
}: ProxiesViewProps) {
  const [selectedGroup, setSelectedGroup] = useState<string>('');
  const [query, setQuery] = useState('');

  const groups = useMemo(() => {
    const entries = Object.values(proxies).filter(
      p => Array.isArray(p.all) && p.all.length > 0 && GROUP_TYPES.has((p.type ?? '').toLowerCase()),
    );
    const globalOrder = proxies.GLOBAL?.all ?? [];
    entries.sort((a, b) => {
      if (a.name === 'GLOBAL') return 1;
      if (b.name === 'GLOBAL') return -1;
      const ia = globalOrder.indexOf(a.name);
      const ib = globalOrder.indexOf(b.name);
      if (ia >= 0 && ib >= 0) return ia - ib;
      if (ia >= 0) return -1;
      if (ib >= 0) return 1;
      return a.name.localeCompare(b.name);
    });
    return entries;
  }, [proxies]);

  const activeGroup = useMemo(() => {
    if (!groups.length) return null;
    return groups.find(g => g.name === selectedGroup) ?? groups[0];
  }, [groups, selectedGroup]);

  const visibleNodes = useMemo(() => {
    if (!activeGroup?.all) return [];
    const needle = query.trim().toLowerCase();
    if (!needle) return activeGroup.all;
    return activeGroup.all.filter(name => {
      const entry = proxies[name];
      return (
        name.toLowerCase().includes(needle) ||
        (entry?.type?.toLowerCase().includes(needle) ?? false)
      );
    });
  }, [activeGroup, proxies, query]);

  if (!running) {
    return (
      <div className="view-stack">
        <p className="view-lead">{t.proxiesSubtitle}</p>
        <section className="glass-card empty-state">{t.noProxiesRunning}</section>
      </div>
    );
  }

  const groupTesting = visibleNodes.some(n => testingNodes[n]);
  const groupTypeLower = (activeGroup?.type ?? '').toLowerCase();
  const isSelectable = groupTypeLower === 'selector' || groupTypeLower === 'select';

  return (
    <div className="view-stack">
      <p className="view-lead">{t.proxiesSubtitle}</p>

      <section className="glass-card">
        <div className="search-bar" style={{ marginBottom: 14 }}>
          <div className="search-field">
            <input
              type="text"
              className="input"
              aria-label={t.searchNodes}
              placeholder={t.searchNodes}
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
          <button
            type="button"
            className="btn"
            disabled={!visibleNodes.length || groupTesting}
            onClick={() => onTestGroup(visibleNodes)}
          >
            {groupTesting ? t.testing : t.testAll}
          </button>
          <button type="button" className="btn" onClick={onRefresh}>
            {t.refresh}
          </button>
        </div>

        <div className="group-tabs" role="tablist" aria-label={t.proxiesTitle}>
          {groups.map(group => {
            const active = activeGroup?.name === group.name;
            return (
              <button
                key={group.name}
                type="button"
                role="tab"
                aria-selected={active}
                aria-pressed={active}
                className="chip"
                title={group.now ? `${group.name} (${group.now})` : group.name}
                onClick={() => setSelectedGroup(group.name)}
              >
                <span>{group.name}</span>
                {group.now && (
                  <span style={{ opacity: 0.72, fontSize: 11 }}>· {group.now}</span>
                )}
              </button>
            );
          })}
        </div>
      </section>

      {activeGroup && (
        <section className="glass-card">
          <div className="card-header">
            <div>
              <h2 className="card-title">{activeGroup.name}</h2>
              <p className="card-subtitle">
                {activeGroup.type}
                {activeGroup.now ? ` · ${t.selectedLabel}: ${activeGroup.now}` : ''}
              </p>
            </div>
            <span className="badge">{visibleNodes.length}</span>
          </div>

          {visibleNodes.length === 0 ? (
            <div className="empty-state">{t.noMatchingNodes}</div>
          ) : (
            <div className="node-grid">
              {visibleNodes.map(nodeName => {
                const info = proxies[nodeName];
                const isSelected = activeGroup.now === nodeName;
                const historyDelay = info?.history?.[info.history.length - 1]?.delay;
                const measured =
                  nodeName in delays ? delays[nodeName] : historyDelay ?? null;
                const tone = delayTone(measured);
                const badgeCls =
                  tone === 'good'
                    ? 'badge-green'
                    : tone === 'warn'
                      ? 'badge-amber'
                      : tone === 'bad'
                        ? 'badge-red'
                        : '';
                const busy = Boolean(testingNodes[nodeName]);

                return (
                  <div
                    key={nodeName}
                    className="node-card"
                    data-selected={isSelected ? 'true' : 'false'}
                  >
                    <button
                      type="button"
                      className="node-select-btn"
                      aria-pressed={isSelected}
                      disabled={!isSelectable}
                      title={nodeName}
                      onClick={() => {
                        if (isSelectable && !isSelected) {
                          onSelectNode(activeGroup.name, nodeName);
                        }
                      }}
                    >
                      <span className="node-name">{nodeName}</span>
                      {isSelected && (
                        <CheckIcon style={{ color: 'var(--accent-solid)', flexShrink: 0 }} />
                      )}
                    </button>
                    <div className="node-foot">
                      <span>{info?.type ?? 'Proxy'}</span>
                      <button
                        type="button"
                        className={`badge ${badgeCls}`}
                        style={{ cursor: 'pointer' }}
                        disabled={busy}
                        aria-label={`${t.testDelay}: ${nodeName}`}
                        onClick={() => onTestNode(nodeName)}
                      >
                        {busy ? '…' : formatDelay(measured)}
                      </button>
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </section>
      )}
    </div>
  );
}
