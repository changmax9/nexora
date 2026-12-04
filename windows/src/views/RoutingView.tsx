import { useEffect, useMemo, useState, type FormEvent } from 'react';
import type { Messages } from '../i18n';

interface RoutingViewProps {
  rules: string[];
  policyTargets: string[];
  saving: boolean;
  t: Messages;
  onSaveRules: (rules: string[]) => Promise<boolean>;
}

const RULE_TYPES = [
  'DOMAIN-SUFFIX',
  'DOMAIN',
  'DOMAIN-KEYWORD',
  'IP-CIDR',
  'IP-CIDR6',
  'GEOIP',
  'GEOSITE',
  'PROCESS-NAME',
  'DST-PORT',
  'SRC-IP-CIDR',
  'MATCH',
];

interface DraftRule {
  index: number | null;
  type: string;
  payload: string;
  target: string;
  noResolve: boolean;
}

function parseRule(raw: string): Omit<DraftRule, 'index'> {
  const parts = raw.split(',').map(s => s.trim());
  const type = parts[0] || 'DOMAIN-SUFFIX';
  if (type.toUpperCase() === 'MATCH') {
    return { type: 'MATCH', payload: '', target: parts[1] || 'DIRECT', noResolve: false };
  }
  const hasNoResolve = parts.slice(3).some(p => p.toLowerCase() === 'no-resolve');
  return {
    type,
    payload: parts[1] || '',
    target: parts[2] || 'DIRECT',
    noResolve: hasNoResolve,
  };
}

function formatRule(draft: Omit<DraftRule, 'index'>): string {
  if (draft.type === 'MATCH') {
    return `MATCH,${draft.target.trim()}`;
  }
  const base = `${draft.type},${draft.payload.trim()},${draft.target.trim()}`;
  return draft.noResolve ? `${base},no-resolve` : base;
}

export function RoutingView({
  rules,
  policyTargets,
  saving,
  t,
  onSaveRules,
}: RoutingViewProps) {
  const [query, setQuery] = useState('');
  const [bulkMode, setBulkMode] = useState(false);
  const [bulkText, setBulkText] = useState('');
  const [draft, setDraft] = useState<DraftRule | null>(null);

  const targets = useMemo(() => {
    const merged = new Set<string>(['DIRECT', 'REJECT', ...policyTargets]);
    return Array.from(merged);
  }, [policyTargets]);

  useEffect(() => {
    if (!draft) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        setDraft(null);
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  }, [draft]);

  const filtered = useMemo(() => {
    const needle = query.trim().toLowerCase();
    return rules
      .map((rule, index) => ({ rule, index }))
      .filter(item => !needle || item.rule.toLowerCase().includes(needle));
  }, [rules, query]);

  const openNew = () => {
    setDraft({
      index: null,
      type: 'DOMAIN-SUFFIX',
      payload: '',
      target: targets[0] ?? 'DIRECT',
      noResolve: false,
    });
  };

  const openEdit = (index: number, raw: string) => {
    setDraft({ index, ...parseRule(raw) });
  };

  const submitDraft = async (e: FormEvent) => {
    e.preventDefault();
    if (!draft) return;
    if (draft.type !== 'MATCH' && !draft.payload.trim()) return;
    if (!draft.target.trim()) return;
    const line = formatRule(draft);
    const next = [...rules];
    if (draft.index === null) {
      next.unshift(line);
    } else {
      next[draft.index] = line;
    }
    const ok = await onSaveRules(next);
    if (ok) setDraft(null);
  };

  const moveRule = (index: number, delta: -1 | 1) => {
    const targetIdx = index + delta;
    if (targetIdx < 0 || targetIdx >= rules.length) return;
    const next = [...rules];
    const [item] = next.splice(index, 1);
    next.splice(targetIdx, 0, item);
    void onSaveRules(next);
  };

  const removeRule = (index: number) => {
    void onSaveRules(rules.filter((_, i) => i !== index));
  };

  const enterBulk = () => {
    setBulkText(rules.join('\n'));
    setBulkMode(true);
  };

  const saveBulk = async () => {
    const parsed = bulkText
      .split(/\r?\n/)
      .map(l => l.trim())
      .filter(l => l.length > 0 && !l.startsWith('#'));
    const ok = await onSaveRules(parsed);
    if (ok) setBulkMode(false);
  };

  return (
    <div className="view-stack">
      <p className="view-lead">{t.routingSubtitle}</p>

      <section className="glass-card">
        <div className="search-bar">
          <div className="search-field">
            <input
              type="text"
              className="input"
              aria-label={t.searchRules}
              placeholder={t.searchRules}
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
          <button type="button" className="btn btn-primary" disabled={saving} onClick={openNew}>
            {t.addRule}
          </button>
          <button
            type="button"
            className="btn"
            disabled={saving}
            onClick={() => (bulkMode ? setBulkMode(false) : enterBulk())}
          >
            {bulkMode ? t.cancel : t.bulkEdit}
          </button>
        </div>
      </section>

      {bulkMode ? (
        <section className="glass-card form-grid">
          <textarea
            className="textarea"
            rows={10}
            aria-label={t.bulkEdit}
            value={bulkText}
            onChange={e => setBulkText(e.target.value)}
            placeholder={'DOMAIN-SUFFIX,example.com,DIRECT\nIP-CIDR,192.168.0.0/16,DIRECT,no-resolve'}
          />
          <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 8 }}>
            <button type="button" className="btn" onClick={() => setBulkMode(false)}>
              {t.cancel}
            </button>
            <button
              type="button"
              className="btn btn-primary"
              disabled={saving}
              onClick={saveBulk}
            >
              {t.applyRules}
            </button>
          </div>
        </section>
      ) : (
        <section className="glass-card">
          <div className="card-header">
            <h2 className="card-title">{t.customRulesCount}</h2>
            <span className="badge">{filtered.length} / {rules.length}</span>
          </div>

          {rules.length === 0 ? (
            <div className="empty-state">{t.noRules}</div>
          ) : filtered.length === 0 ? (
            <div className="empty-state">{t.noMatchingRules}</div>
          ) : (
            <div className="item-list">
              {filtered.map(({ rule, index }) => (
                <div key={`${index}-${rule}`} className="list-row">
                  <span className="mono selectable" style={{ overflowWrap: 'anywhere' }}>
                    {rule}
                  </span>
                  <div className="row-actions">
                    <button
                      type="button"
                      className="btn btn-sm"
                      disabled={saving || index === 0}
                      aria-label={t.moveUp}
                      title={t.moveUp}
                      onClick={() => moveRule(index, -1)}
                    >
                      ↑
                    </button>
                    <button
                      type="button"
                      className="btn btn-sm"
                      disabled={saving || index === rules.length - 1}
                      aria-label={t.moveDown}
                      title={t.moveDown}
                      onClick={() => moveRule(index, 1)}
                    >
                      ↓
                    </button>
                    <button
                      type="button"
                      className="btn btn-sm"
                      disabled={saving}
                      onClick={() => openEdit(index, rule)}
                    >
                      {t.editRule}
                    </button>
                    <button
                      type="button"
                      className="btn btn-sm btn-danger"
                      disabled={saving}
                      onClick={() => removeRule(index)}
                    >
                      {t.delete}
                    </button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </section>
      )}

      {draft && (
        <div
          className="modal-backdrop"
          role="presentation"
          onClick={e => {
            if (e.target === e.currentTarget) setDraft(null);
          }}
        >
          <form
            className="modal-panel form-grid"
            role="dialog"
            aria-modal="true"
            aria-labelledby="rule-modal-title"
            onSubmit={submitDraft}
          >
            <h2 id="rule-modal-title" style={{ margin: 0, fontSize: 18 }}>
              {draft.index === null ? t.addRule : t.editRule}
            </h2>
            <div>
              <label className="field-label" htmlFor="rule-type-select">
                {t.ruleType}
              </label>
              <select
                id="rule-type-select"
                className="select"
                value={draft.type}
                onChange={e => setDraft({ ...draft, type: e.target.value })}
              >
                {RULE_TYPES.map(rt => (
                  <option key={rt} value={rt}>
                    {rt}
                  </option>
                ))}
              </select>
            </div>
            {draft.type !== 'MATCH' && (
              <div>
                <label className="field-label" htmlFor="rule-payload-input">
                  {t.rulePayload}
                </label>
                <input
                  id="rule-payload-input"
                  type="text"
                  className="input mono"
                  value={draft.payload}
                  onChange={e => setDraft({ ...draft, payload: e.target.value })}
                  placeholder="example.com"
                  required
                />
              </div>
            )}
            <div>
              <label className="field-label" htmlFor="rule-target-input">
                {t.ruleTarget}
              </label>
              <input
                id="rule-target-input"
                type="text"
                className="input"
                list="nexora-policy-targets"
                value={draft.target}
                onChange={e => setDraft({ ...draft, target: e.target.value })}
                required
              />
              <datalist id="nexora-policy-targets">
                {targets.map(item => (
                  <option key={item} value={item} />
                ))}
              </datalist>
            </div>
            {draft.type.startsWith('IP-') || draft.type === 'GEOIP' ? (
              <label style={{ display: 'flex', alignItems: 'center', gap: 8, fontSize: 12.5 }}>
                <input
                  type="checkbox"
                  checked={draft.noResolve}
                  onChange={e => setDraft({ ...draft, noResolve: e.target.checked })}
                />
                {t.noResolve}
              </label>
            ) : null}
            <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 8, marginTop: 4 }}>
              <button type="button" className="btn" onClick={() => setDraft(null)}>
                {t.cancel}
              </button>
              <button type="submit" className="btn btn-primary" disabled={saving}>
                {t.save}
              </button>
            </div>
          </form>
        </div>
      )}
    </div>
  );
}
