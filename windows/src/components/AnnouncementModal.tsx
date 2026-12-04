import { useEffect } from 'react';
import type { Messages } from '../i18n';
import { resolveAnnouncementText } from '../lib/announcements';
import type { Announcement, AnnouncementKind, ResolvedLanguage } from '../types';
import { MegaphoneIcon } from './Icons';

interface AnnouncementModalProps {
  announcement: Announcement;
  lang: ResolvedLanguage;
  t: Messages;
  onDismiss: () => void;
  onOpenAction: (url: string) => void;
}

function kindBadge(kind: AnnouncementKind, t: Messages) {
  switch (kind) {
    case 'update':
      return { text: t.announcementUpdate, cls: 'badge-accent' };
    case 'warning':
      return { text: t.announcementWarning, cls: 'badge-amber' };
    case 'maintenance':
      return { text: t.announcementMaintenance, cls: 'badge-red' };
    default:
      return { text: t.announcementNotice, cls: 'badge-accent' };
  }
}

export function AnnouncementModal({
  announcement,
  lang,
  t,
  onDismiss,
  onOpenAction,
}: AnnouncementModalProps) {
  const content = resolveAnnouncementText(announcement, lang);
  const badgeInfo = kindBadge(content.kind, t);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        onDismiss();
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  }, [onDismiss]);

  return (
    <div
      className="modal-backdrop"
      role="presentation"
      onClick={e => {
        if (e.target === e.currentTarget) onDismiss();
      }}
    >
      <div
        className="modal-panel"
        role="dialog"
        aria-modal="true"
        aria-labelledby="announcement-modal-title"
      >
        <div className="card-header" style={{ marginBottom: 14 }}>
          <span className={`badge ${badgeInfo.cls}`}>
            <MegaphoneIcon size={13} />
            {content.badge ?? badgeInfo.text}
          </span>
          {announcement.publishedAt && (
            <span className="meta-label">
              {new Date(announcement.publishedAt).toLocaleDateString()}
            </span>
          )}
        </div>
        <h2
          id="announcement-modal-title"
          style={{ margin: '0 0 10px', fontSize: 19, fontWeight: 650 }}
        >
          {content.title}
        </h2>
        <p
          className="selectable"
          style={{
            margin: '0 0 20px',
            whiteSpace: 'pre-wrap',
            color: 'var(--text-secondary)',
            lineHeight: 1.6,
          }}
        >
          {content.body}
        </p>
        <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 10 }}>
          {content.actionUrl && (
            <button
              type="button"
              className="btn"
              onClick={() => onOpenAction(content.actionUrl!)}
            >
              {content.actionTitle ?? t.announcementLearnMore}
            </button>
          )}
          <button type="button" className="btn btn-primary" onClick={onDismiss} autoFocus>
            {t.announcementAck}
          </button>
        </div>
      </div>
    </div>
  );
}
