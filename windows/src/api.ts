import { invoke } from '@tauri-apps/api/core';
import type {
  AnnouncementEnvelope,
  AppStatus,
  CompareResult,
  ConnectionsPayload,
  DelayResult,
  OutboundMode,
  ProxiesPayload,
} from './types';

export function isTauriRuntime(): boolean {
  return (
    typeof window !== 'undefined' &&
    typeof (window as unknown as { __TAURI_INTERNALS__?: { invoke?: unknown } })
      .__TAURI_INTERNALS__?.invoke === 'function'
  );
}

async function runCommand<T>(action: string, payload: Record<string, unknown> = {}): Promise<T> {
  if (!isTauriRuntime()) {
    throw new Error('Nexora desktop runtime is unavailable in browser preview.');
  }
  return invoke<T>('command', { action, payload });
}

export const api = {
  status: () => runCommand<AppStatus>('status'),
  start: () => runCommand<AppStatus>('start'),
  stop: () => runCommand<AppStatus>('stop'),
  setProxy: (enabled: boolean) => runCommand<AppStatus>('setProxy', { enabled }),
  setTun: (enabled: boolean) => runCommand<AppStatus>('setTun', { enabled }),
  setMode: (mode: OutboundMode) => runCommand<AppStatus>('setMode', { mode }),
  setRules: (rules: string[]) => runCommand<AppStatus>('setRules', { rules }),
  importProfileUrl: (url: string, name?: string) =>
    runCommand<AppStatus>('importProfile', name?.trim() ? { name: name.trim(), url } : { url }),
  importProfileYaml: (yaml: string, name?: string) =>
    runCommand<AppStatus>('importProfile', name?.trim() ? { name: name.trim(), yaml } : { yaml }),
  selectProfile: (id: string) => runCommand<AppStatus>('selectProfile', { id }),
  renameProfile: (id: string, name: string) =>
    runCommand<AppStatus>('renameProfile', { id, name }),
  refreshProfile: (id?: string) =>
    runCommand<AppStatus>('refreshProfile', id ? { id } : {}),
  removeProfile: (id: string) => runCommand<AppStatus>('removeProfile', { id }),
  proxies: () => runCommand<ProxiesPayload>('proxies'),
  selectNode: (group: string, name: string) =>
    runCommand<{ group: string; name: string }>('selectNode', { group, name }),
  delay: (name: string, url?: string, timeout?: number) =>
    runCommand<DelayResult>('delay', {
      name,
      ...(url ? { url } : {}),
      ...(timeout ? { timeout } : {}),
    }),
  connections: () => runCommand<ConnectionsPayload>('connections'),
  closeConnection: (id: string) => runCommand<null>('closeConnection', { id }),
  compare: (url: string) => runCommand<CompareResult>('compare', { url }),
  cancelCompare: () => runCommand<null>('cancelCompare'),
  announcement: () => runCommand<AnnouncementEnvelope>('announcement'),
  openAnnouncement: (url: string) => runCommand<null>('openAnnouncement', { url }),
  quit: () => runCommand<null>('quit'),
};
