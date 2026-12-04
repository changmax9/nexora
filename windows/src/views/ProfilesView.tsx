import { useEffect, useRef, useState, type ChangeEvent, type FormEvent } from 'react';
import type { Messages } from '../i18n';
import type { ProfileSummary } from '../types';

interface ProfilesViewProps {
  profiles: ProfileSummary[];
  busy: boolean;
  t: Messages;
  onImportUrl: (url: string, name?: string) => Promise<boolean>;
  onImportYaml: (yaml: string, name?: string) => Promise<boolean>;
  onSelectProfile: (id: string) => Promise<boolean>;
  onRefreshProfile: (id: string) => Promise<boolean>;
  onRenameProfile: (id: string, name: string) => Promise<boolean>;
  onRemoveProfile: (id: string) => Promise<boolean>;
}

export function ProfilesView({
  profiles,
  busy,
  t,
  onImportUrl,
  onImportYaml,
  onSelectProfile,
  onRefreshProfile,
  onRenameProfile,
  onRemoveProfile,
}: ProfilesViewProps) {
  const [tab, setTab] = useState<'url' | 'yaml'>('url');
  const [name, setName] = useState('');
  const [url, setUrl] = useState('');
  const [yaml, setYaml] = useState('');
  const [renaming, setRenaming] = useState<{ id: string; name: string } | null>(null);
  const [confirmRemoveId, setConfirmRemoveId] = useState<string | null>(null);
  const fileRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (!renaming && !confirmRemoveId) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        setRenaming(null);
        setConfirmRemoveId(null);
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  }, [renaming, confirmRemoveId]);

  const handleImport = async (e: FormEvent) => {
    e.preventDefault();
    if (tab === 'url') {
      if (!url.trim()) return;
      const ok = await onImportUrl(url.trim(), name.trim() || undefined);
      if (ok) {
        setUrl('');
        setName('');
      }
    } else {
      if (!yaml.trim()) return;
      const ok = await onImportYaml(yaml, name.trim() || undefined);
      if (ok) {
        setYaml('');
        setName('');
      }
    }
  };

  const handleFileChange = async (e: ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;
    const text = await file.text();
    setYaml(text);
    if (!name.trim()) {
      setName(file.name.replace(/\.(ya?ml)$/i, ''));
    }
    e.target.value = '';
  };

  const handleRenameSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!renaming || !renaming.name.trim()) return;
    const ok = await onRenameProfile(renaming.id, renaming.name.trim());
    if (ok) setRenaming(null);
  };

  return (
    <div className="view-stack">
      <p className="view-lead">{t.profilesSubtitle}</p>

      <section className="glass-card">
        <div className="card-header">
          <div className="segmented" role="group" aria-label={t.importProfile}>
            <button
              type="button"
              className="segmented-btn"
              aria-pressed={tab === 'url'}
              onClick={() => setTab('url')}
            >
              {t.importUrlTab}
            </button>
            <button
              type="button"
              className="segmented-btn"
              aria-pressed={tab === 'yaml'}
              onClick={() => setTab('yaml')}
            >
              {t.importYamlTab}
            </button>
          </div>
          {tab === 'yaml' && (
            <>
              <input
                ref={fileRef}
                type="file"
                accept=".yaml,.yml,text/yaml,text/plain"
                style={{ display: 'none' }}
                onChange={handleFileChange}
              />
              <button
                type="button"
                className="btn btn-sm"
                onClick={() => fileRef.current?.click()}
              >
                {t.chooseYamlFile}
              </button>
            </>
          )}
        </div>

        <form onSubmit={handleImport} className="form-grid">
          <div className={tab === 'url' ? 'form-grid-2' : 'form-grid'}>
            <div>
              <label className="field-label" htmlFor="profile-name-input">
                {t.profileNameLabel}
              </label>
              <input
                id="profile-name-input"
                type="text"
                className="input"
                value={name}
                onChange={e => setName(e.target.value)}
                placeholder={t.profileNamePlaceholder}
              />
            </div>
            {tab === 'url' ? (
              <div>
                <label className="field-label" htmlFor="profile-url-input">
                  {t.subscriptionUrlLabel}
                </label>
                <input
                  id="profile-url-input"
                  type="url"
                  className="input"
                  value={url}
                  onChange={e => setUrl(e.target.value)}
                  placeholder={t.subscriptionUrlPlaceholder}
                  required
                />
              </div>
            ) : (
              <div>
                <label className="field-label" htmlFor="profile-yaml-input">
                  {t.yamlContentLabel}
                </label>
                <textarea
                  id="profile-yaml-input"
                  className="textarea"
                  value={yaml}
                  onChange={e => setYaml(e.target.value)}
                  placeholder={t.yamlPlaceholder}
                  required
                />
              </div>
            )}
          </div>
          <div style={{ display: 'flex', justifyContent: 'flex-end' }}>
            <button
              type="submit"
              className="btn btn-primary"
              disabled={busy || (tab === 'url' ? !url.trim() : !yaml.trim())}
            >
              {busy ? t.importing : t.importProfile}
            </button>
          </div>
        </form>
      </section>

      <section className="glass-card">
        <div className="card-header">
          <h2 className="card-title">{t.profilesTitle}</h2>
          <span className="badge">{profiles.length}</span>
        </div>

        {profiles.length === 0 ? (
          <div className="empty-state">{t.noProfiles}</div>
        ) : (
          <div className="item-list">
            {profiles.map(profile => (
              <div
                key={profile.id}
                className="list-row"
                data-active={profile.active ? 'true' : 'false'}
              >
                <div style={{ minWidth: 0 }}>
                  <div style={{ display: 'flex', alignItems: 'center', gap: 8, flexWrap: 'wrap' }}>
                    <strong style={{ overflow: 'hidden', textOverflow: 'ellipsis' }}>
                      {profile.name}
                    </strong>
                    <span className={`badge ${profile.remote ? 'badge-accent' : ''}`}>
                      {profile.remote ? t.remoteBadge : t.localBadge}
                    </span>
                    {profile.active && (
                      <span className="badge badge-green">{t.activeBadge}</span>
                    )}
                  </div>
                </div>
                <div className="row-actions">
                  {!profile.active && (
                    <button
                      type="button"
                      className="btn btn-sm btn-primary"
                      disabled={busy}
                      onClick={() => void onSelectProfile(profile.id)}
                    >
                      {t.activate}
                    </button>
                  )}
                  {profile.remote && (
                    <button
                      type="button"
                      className="btn btn-sm"
                      disabled={busy}
                      onClick={() => void onRefreshProfile(profile.id)}
                    >
                      {t.refresh}
                    </button>
                  )}
                  <button
                    type="button"
                    className="btn btn-sm"
                    disabled={busy}
                    onClick={() => setRenaming({ id: profile.id, name: profile.name })}
                  >
                    {t.rename}
                  </button>
                  <button
                    type="button"
                    className="btn btn-sm btn-danger"
                    disabled={busy}
                    onClick={() => setConfirmRemoveId(profile.id)}
                  >
                    {t.remove}
                  </button>
                </div>
              </div>
            ))}
          </div>
        )}
      </section>

      {renaming && (
        <div
          className="modal-backdrop"
          role="presentation"
          onClick={e => {
            if (e.target === e.currentTarget) setRenaming(null);
          }}
        >
          <form
            className="modal-panel form-grid"
            role="dialog"
            aria-modal="true"
            aria-labelledby="rename-modal-title"
            onSubmit={handleRenameSubmit}
          >
            <h2 id="rename-modal-title" style={{ margin: 0, fontSize: 18 }}>
              {t.rename}
            </h2>
            <div>
              <label className="field-label" htmlFor="rename-profile-input">
                {t.profileNameLabel}
              </label>
              <input
                id="rename-profile-input"
                type="text"
                className="input"
                value={renaming.name}
                onChange={e => setRenaming({ ...renaming, name: e.target.value })}
                autoFocus
                required
              />
            </div>
            <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 8 }}>
              <button type="button" className="btn" onClick={() => setRenaming(null)}>
                {t.cancel}
              </button>
              <button type="submit" className="btn btn-primary" disabled={busy}>
                {t.save}
              </button>
            </div>
          </form>
        </div>
      )}

      {confirmRemoveId && (
        <div
          className="modal-backdrop"
          role="presentation"
          onClick={e => {
            if (e.target === e.currentTarget) setConfirmRemoveId(null);
          }}
        >
          <div
            className="modal-panel form-grid"
            role="dialog"
            aria-modal="true"
            aria-labelledby="remove-modal-title"
          >
            <h2 id="remove-modal-title" style={{ margin: 0, fontSize: 18 }}>
              {t.remove}
            </h2>
            <p style={{ margin: 0, color: 'var(--text-secondary)' }}>{t.confirmDelete}</p>
            <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 8 }}>
              <button type="button" className="btn" onClick={() => setConfirmRemoveId(null)}>
                {t.cancel}
              </button>
              <button
                type="button"
                className="btn btn-danger"
                disabled={busy}
                onClick={async () => {
                  const id = confirmRemoveId;
                  setConfirmRemoveId(null);
                  await onRemoveProfile(id);
                }}
              >
                {t.remove}
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
