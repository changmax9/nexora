import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { api, isTauriRuntime } from './api';
import { AnnouncementModal } from './components/AnnouncementModal';
import { Rail } from './components/Rail';
import { TopBar } from './components/TopBar';
import { getMessages } from './i18n';
import {
  isAnnouncementActive,
  markAnnouncementDismissed,
  shouldAutoShowAnnouncement,
} from './lib/announcements';
import { formatError } from './lib/format';
import { loadPrefs, savePrefs } from './lib/prefs';
import type {
  Announcement,
  AppSection,
  AppStatus,
  CompareResult,
  ConnectionEntry,
  OutboundMode,
  ProxyEntry,
  UserPrefs,
} from './types';
import { ConnectionsView } from './views/ConnectionsView';
import { DashboardView, type TrafficStats } from './views/DashboardView';
import { DiagnosticsView } from './views/DiagnosticsView';
import { ProfilesView } from './views/ProfilesView';
import { ProxiesView } from './views/ProxiesView';
import { RoutingView } from './views/RoutingView';
import { SettingsView } from './views/SettingsView';

const EMPTY_STATUS: AppStatus = {
  running: false,
  systemProxy: false,
  tun: false,
  mixedPort: null,
  mode: 'rule',
  profiles: [],
  rules: [],
};

const EMPTY_TRAFFIC: TrafficStats = {
  upSpeed: 0,
  downSpeed: 0,
  upTotal: 0,
  downTotal: 0,
  activeCount: 0,
};

export function App() {
  const desktop = isTauriRuntime();
  const [section, setSection] = useState<AppSection>('dashboard');
  const [prefs, setPrefs] = useState<UserPrefs>(() => loadPrefs());
  const [status, setStatus] = useState<AppStatus>(EMPTY_STATUS);
  const [error, setError] = useState<string | null>(null);
  const [busyAction, setBusyAction] = useState<string | null>(null);

  const [proxies, setProxies] = useState<Record<string, ProxyEntry>>({});
  const [delays, setDelays] = useState<Record<string, number | null>>({});
  const [testingNodes, setTestingNodes] = useState<Record<string, boolean>>({});

  const [connections, setConnections] = useState<ConnectionEntry[]>([]);
  const [traffic, setTraffic] = useState<TrafficStats>(EMPTY_TRAFFIC);
  const [connectionsPaused, setConnectionsPaused] = useState(false);
  const prevSampleRef = useRef<{ up: number; down: number; ts: number } | null>(null);

  const [compareUrl, setCompareUrl] = useState('https://www.google.com');
  const [compareResult, setCompareResult] = useState<CompareResult | null>(null);
  const [compareStale, setCompareStale] = useState(false);
  const [comparing, setComparing] = useState(false);
  const compareSeqRef = useRef(0);

  const [activeAnnouncement, setActiveAnnouncement] = useState<Announcement | null>(null);
  const [showAnnouncement, setShowAnnouncement] = useState(false);
  const [checkingAnnouncement, setCheckingAnnouncement] = useState(false);
  const [announcementEmptyNote, setAnnouncementEmptyNote] = useState(false);
  const shellRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const el = shellRef.current as (HTMLDivElement & { inert?: boolean }) | null;
    if (el) el.inert = showAnnouncement;
  }, [showAnnouncement]);

  const { lang, t } = useMemo(() => getMessages(prefs.language), [prefs.language]);

  const updatePrefs = useCallback((patch: Partial<UserPrefs>) => {
    setPrefs(prev => {
      const next = { ...prev, ...patch };
      savePrefs(next);
      return next;
    });
  }, []);

  // Apply appearance tokens and accessibility attributes to document root.
  useEffect(() => {
    const root = document.documentElement;
    const mq = window.matchMedia('(prefers-color-scheme: dark)');
    const applyTheme = () => {
      const resolved = prefs.theme === 'system' ? (mq.matches ? 'dark' : 'light') : prefs.theme;
      root.dataset.theme = resolved;
    };
    applyTheme();
    mq.addEventListener('change', applyTheme);
    root.dataset.accent = prefs.accent;
    root.dataset.reduceMotion = String(prefs.reduceMotion);
    root.dataset.reduceTransparency = String(prefs.reduceTransparency);
    root.style.setProperty('--blur-strength', String(prefs.blurStrength));
    root.lang = lang;
    return () => mq.removeEventListener('change', applyTheme);
  }, [prefs, lang]);

  const invalidateCompare = useCallback(() => {
    compareSeqRef.current += 1;
    setComparing(false);
    setCompareStale(prev => (compareResult ? true : prev));
  }, [compareResult]);

  const loadProxies = useCallback(async () => {
    if (!desktop) return;
    try {
      const res = await api.proxies();
      setProxies(res.proxies ?? {});
    } catch {
      // Core may have just stopped; status polling reconciles UI state.
    }
  }, [desktop]);

  const refreshStatus = useCallback(async () => {
    if (!desktop) return;
    try {
      const next = await api.status();
      setStatus(next);
    } catch (err) {
      setError(formatError(err));
    }
  }, [desktop]);

  useEffect(() => {
    if (!desktop) return;
    void refreshStatus();
    void (async () => {
      try {
        const env = await api.announcement();
        if (env?.schemaVersion === 1 && isAnnouncementActive(env.announcement)) {
          setActiveAnnouncement(env.announcement);
          if (env.announcement && shouldAutoShowAnnouncement(env.announcement)) {
            setShowAnnouncement(true);
          }
        }
      } catch {
        // Announcement feed is non-critical on startup.
      }
    })();
  }, [desktop, refreshStatus]);

  useEffect(() => {
    if (!desktop) return;
    if (status.running) {
      void loadProxies();
    } else {
      setProxies({});
      setDelays({});
      setConnections([]);
      setTraffic(EMPTY_TRAFFIC);
      prevSampleRef.current = null;
    }
  }, [desktop, status.running, loadProxies]);

  // Poll /connections only while running and viewing dashboard or connections.
  useEffect(() => {
    if (!desktop || !status.running) return;
    if (section !== 'dashboard' && section !== 'connections') return;
    if (section === 'connections' && connectionsPaused) return;

    let cancelled = false;
    const poll = async () => {
      try {
        const data = await api.connections();
        if (cancelled) return;
        const list = Array.isArray(data.connections) ? data.connections : [];
        const up = data.uploadTotal ?? 0;
        const down = data.downloadTotal ?? 0;
        const now = Date.now();
        const prev = prevSampleRef.current;
        let upSpeed = 0;
        let downSpeed = 0;
        if (prev && now > prev.ts && up >= prev.up && down >= prev.down) {
          const dt = (now - prev.ts) / 1000;
          upSpeed = (up - prev.up) / dt;
          downSpeed = (down - prev.down) / dt;
        }
        prevSampleRef.current = { up, down, ts: now };
        setConnections(list);
        setTraffic({
          upSpeed,
          downSpeed,
          upTotal: up,
          downTotal: down,
          activeCount: list.length,
        });
      } catch {
        if (!cancelled) void refreshStatus();
      }
    };

    void poll();
    const timer = window.setInterval(() => void poll(), 2000);
    return () => {
      cancelled = true;
      window.clearInterval(timer);
    };
  }, [desktop, status.running, section, connectionsPaused, refreshStatus]);

  const runStatusMutation = useCallback(
    async (actionKey: string, task: () => Promise<AppStatus>, routeChanged = true): Promise<boolean> => {
      setError(null);
      setBusyAction(actionKey);
      if (routeChanged) invalidateCompare();
      try {
        const next = await task();
        setStatus(next);
        return true;
      } catch (err) {
        setError(formatError(err));
        await refreshStatus();
        return false;
      } finally {
        setBusyAction(null);
      }
    },
    [invalidateCompare, refreshStatus],
  );

  const handleToggleCore = () =>
    void runStatusMutation('core', () => (status.running ? api.stop() : api.start()));

  const handleToggleProxy = (enabled: boolean) =>
    void runStatusMutation('proxy', () => api.setProxy(enabled));

  const handleToggleTun = (enabled: boolean) =>
    void runStatusMutation('tun', () => api.setTun(enabled));

  const handleChangeMode = (mode: OutboundMode) =>
    void runStatusMutation('mode', () => api.setMode(mode));

  const handleSelectNode = async (group: string, name: string) => {
    setError(null);
    invalidateCompare();
    try {
      await api.selectNode(group, name);
      await loadProxies();
    } catch (err) {
      setError(formatError(err));
    }
  };

  const handleTestNode = useCallback(
    async (name: string) => {
      setTestingNodes(prev => ({ ...prev, [name]: true }));
      try {
        const res = await api.delay(name, prefs.delayUrl, prefs.delayTimeout);
        setDelays(prev => ({ ...prev, [name]: typeof res.delay === 'number' ? res.delay : null }));
      } catch {
        setDelays(prev => ({ ...prev, [name]: null }));
      } finally {
        setTestingNodes(prev => ({ ...prev, [name]: false }));
      }
    },
    [prefs.delayUrl, prefs.delayTimeout],
  );

  const handleTestGroup = async (names: string[]) => {
    const queue = [...names];
    const workers = Array.from({ length: Math.min(4, queue.length) }, async () => {
      while (queue.length > 0) {
        const next = queue.shift();
        if (next) await handleTestNode(next);
      }
    });
    await Promise.all(workers);
  };

  const handleCompare = async (url: string) => {
    setError(null);
    const seq = ++compareSeqRef.current;
    setComparing(true);
    setCompareStale(false);
    try {
      const res = await api.compare(url);
      if (compareSeqRef.current === seq) {
        setCompareResult(res);
      }
    } catch (err) {
      if (compareSeqRef.current === seq) {
        setError(formatError(err));
      }
    } finally {
      if (compareSeqRef.current === seq) {
        setComparing(false);
      }
    }
  };

  const handleCancelCompare = async () => {
    compareSeqRef.current += 1;
    setComparing(false);
    try {
      await api.cancelCompare();
    } catch {
      // Ignore cancel errors.
    }
  };

  const handleCloseConnection = async (id: string) => {
    try {
      await api.closeConnection(id);
      setConnections(prev => prev.filter(c => c.id !== id));
    } catch (err) {
      setError(formatError(err));
    }
  };

  const handleCloseMany = async (ids: string[]) => {
    await Promise.allSettled(ids.map(id => api.closeConnection(id)));
    const closed = new Set(ids);
    setConnections(prev => prev.filter(c => !closed.has(c.id)));
  };

  const handleCheckAnnouncement = async () => {
    setError(null);
    setAnnouncementEmptyNote(false);
    setCheckingAnnouncement(true);
    try {
      const env = await api.announcement();
      if (env?.schemaVersion === 1 && isAnnouncementActive(env.announcement)) {
        setActiveAnnouncement(env.announcement);
        setShowAnnouncement(true);
      } else {
        setActiveAnnouncement(null);
        setAnnouncementEmptyNote(true);
      }
    } catch (err) {
      setError(formatError(err));
    } finally {
      setCheckingAnnouncement(false);
    }
  };

  const handleDismissAnnouncement = () => {
    if (activeAnnouncement) {
      markAnnouncementDismissed(activeAnnouncement);
    }
    setShowAnnouncement(false);
  };

  const handleOpenAnnouncementUrl = async (url: string) => {
    try {
      await api.openAnnouncement(url);
    } catch (err) {
      setError(formatError(err));
    }
  };

  const policyTargets = useMemo(() => {
    return Object.values(proxies)
      .filter(p => Array.isArray(p.all) && p.all.length > 0 && p.name !== 'GLOBAL')
      .map(p => p.name);
  }, [proxies]);

  return (
    <>
      <div className="app-backdrop" aria-hidden="true" />
      <div
        ref={shellRef}
        className="app-shell"
        aria-hidden={showAnnouncement ? 'true' : undefined}
      >
        <Rail
          section={section}
          onSelect={next => {
            setSection(next);
            if ((next === 'proxies' || next === 'routing') && status.running) {
              void loadProxies();
            }
          }}
          t={t}
          hasAnnouncement={Boolean(activeAnnouncement)}
          onOpenAnnouncement={() => setShowAnnouncement(true)}
        />

        <main className="stage">
          <TopBar
            section={section}
            status={status}
            busyCore={busyAction === 'core'}
            t={t}
            onToggleCore={handleToggleCore}
            onQuickEdit={() => setSection(status.profiles.length > 0 ? 'routing' : 'profiles')}
          />

          {!desktop && (
            <div className="banner banner-warn">
              <span>{t.desktopOnlyBanner}</span>
            </div>
          )}

          {error && (
            <div className="banner banner-error" role="alert">
              <span>{error}</span>
              <button
                type="button"
                className="btn btn-sm btn-ghost"
                onClick={() => setError(null)}
              >
                {t.dismiss}
              </button>
            </div>
          )}

          <div className="stage-scroll">
            {section === 'dashboard' && (
              <DashboardView
                status={status}
                traffic={traffic}
                busyAction={busyAction}
                t={t}
                onToggleCore={handleToggleCore}
                onToggleProxy={handleToggleProxy}
                onToggleTun={handleToggleTun}
                onChangeMode={handleChangeMode}
                onNavigate={setSection}
              />
            )}

            {section === 'diagnostics' && (
              <DiagnosticsView
                status={status}
                compareUrl={compareUrl}
                compareResult={compareResult}
                compareStale={compareStale}
                comparing={comparing}
                t={t}
                onChangeUrl={setCompareUrl}
                onCompare={handleCompare}
                onCancelCompare={handleCancelCompare}
              />
            )}

            {section === 'proxies' && (
              <ProxiesView
                running={status.running}
                proxies={proxies}
                delays={delays}
                testingNodes={testingNodes}
                t={t}
                onSelectNode={handleSelectNode}
                onTestNode={handleTestNode}
                onTestGroup={handleTestGroup}
                onRefresh={() => void loadProxies()}
              />
            )}

            {section === 'routing' && (
              <RoutingView
                rules={status.rules}
                policyTargets={policyTargets}
                saving={busyAction === 'rules'}
                t={t}
                onSaveRules={rules =>
                  runStatusMutation('rules', () => api.setRules(rules))
                }
              />
            )}

            {section === 'profiles' && (
              <ProfilesView
                profiles={status.profiles}
                busy={busyAction === 'profiles'}
                t={t}
                onImportUrl={(url, name) =>
                  runStatusMutation('profiles', () => api.importProfileUrl(url, name), false)
                }
                onImportYaml={(yaml, name) =>
                  runStatusMutation('profiles', () => api.importProfileYaml(yaml, name), false)
                }
                onSelectProfile={id =>
                  runStatusMutation('profiles', () => api.selectProfile(id))
                }
                onRefreshProfile={id =>
                  runStatusMutation('profiles', () => api.refreshProfile(id))
                }
                onRenameProfile={(id, name) =>
                  runStatusMutation('profiles', () => api.renameProfile(id, name), false)
                }
                onRemoveProfile={id =>
                  runStatusMutation('profiles', () => api.removeProfile(id))
                }
              />
            )}

            {section === 'connections' && (
              <ConnectionsView
                running={status.running}
                connections={connections}
                uploadTotal={traffic.upTotal}
                downloadTotal={traffic.downTotal}
                paused={connectionsPaused}
                t={t}
                onTogglePause={() => setConnectionsPaused(p => !p)}
                onCloseConnection={handleCloseConnection}
                onCloseMany={handleCloseMany}
              />
            )}

            {section === 'settings' && (
              <SettingsView
                prefs={prefs}
                checkingAnnouncement={checkingAnnouncement}
                announcementEmptyNote={announcementEmptyNote}
                t={t}
                onUpdatePrefs={updatePrefs}
                onCheckAnnouncement={handleCheckAnnouncement}
                onQuit={() => void api.quit().catch(err => setError(formatError(err)))}
              />
            )}
          </div>
        </main>
      </div>

      {showAnnouncement && activeAnnouncement && (
        <AnnouncementModal
          announcement={activeAnnouncement}
          lang={lang}
          t={t}
          onDismiss={handleDismissAnnouncement}
          onOpenAction={handleOpenAnnouncementUrl}
        />
      )}
    </>
  );
}
