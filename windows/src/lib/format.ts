export function formatBytes(bytes: number | undefined | null): string {
  const n = typeof bytes === 'number' && Number.isFinite(bytes) && bytes > 0 ? bytes : 0;
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  let value = n;
  let idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx += 1;
  }
  const digits = idx === 0 ? 0 : value >= 100 ? 0 : value >= 10 ? 1 : 2;
  return `${value.toFixed(digits)} ${units[idx]}`;
}

export function formatSpeed(bytesPerSec: number): string {
  return `${formatBytes(Math.max(0, bytesPerSec))}/s`;
}

export function formatDelay(delay: number | undefined | null): string {
  if (typeof delay !== 'number' || !Number.isFinite(delay) || delay <= 0) {
    return '—';
  }
  return `${Math.round(delay)} ms`;
}

export function delayTone(delay: number | undefined | null): 'good' | 'warn' | 'bad' | 'idle' {
  if (typeof delay !== 'number' || !Number.isFinite(delay) || delay <= 0) {
    return 'idle';
  }
  if (delay < 200) return 'good';
  if (delay < 500) return 'warn';
  return 'bad';
}

export function extractAppName(process?: string, processPath?: string): string {
  const direct = process?.trim();
  if (direct) return direct;
  const raw = processPath?.trim();
  if (!raw) return 'System';
  const parts = raw.split(/[\\/]/).filter(Boolean);
  return parts[parts.length - 1] || 'System';
}

export function formatError(err: unknown): string {
  if (typeof err === 'string') return err;
  if (err instanceof Error && err.message) return err.message;
  return 'Unexpected error.';
}
