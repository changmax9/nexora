import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { LANGUAGE_OPTIONS, type Messages } from '../i18n';
import type { AppLanguage } from '../types';
import { CheckIcon, ChevronDownIcon } from './Icons';

interface LanguageSelectorProps {
  value: AppLanguage;
  onChange: (lang: AppLanguage) => void;
  t: Messages;
}

interface MenuPos {
  top: number;
  left: number;
  width: number;
  maxHeight: number;
}

export function LanguageSelector({ value, onChange, t }: LanguageSelectorProps) {
  const [open, setOpen] = useState(false);
  const [pos, setPos] = useState<MenuPos | null>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);

  const labelFor = (code: AppLanguage) => {
    if (code === 'system') return t.systemDefault;
    return LANGUAGE_OPTIONS.find(o => o.code === code)?.nativeLabel ?? code;
  };

  useLayoutEffect(() => {
    if (!open || !triggerRef.current) return;
    const updatePosition = () => {
      const rect = triggerRef.current?.getBoundingClientRect();
      if (!rect) return;
      const spaceBelow = window.innerHeight - rect.bottom - 12;
      const spaceAbove = rect.top - 12;
      const menuMax = 280;
      const openUpward = spaceBelow < 180 && spaceAbove > spaceBelow;
      const maxHeight = Math.max(120, Math.min(menuMax, openUpward ? spaceAbove : spaceBelow));
      const top = openUpward ? Math.max(12, rect.top - maxHeight - 6) : rect.bottom + 6;
      setPos({
        top,
        left: Math.max(12, Math.min(rect.left, window.innerWidth - rect.width - 12)),
        width: rect.width,
        maxHeight,
      });
    };
    updatePosition();
    window.addEventListener('resize', updatePosition);
    window.addEventListener('scroll', updatePosition, true);
    return () => {
      window.removeEventListener('resize', updatePosition);
      window.removeEventListener('scroll', updatePosition, true);
    };
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const onPointerDown = (e: MouseEvent) => {
      const target = e.target as Node;
      if (triggerRef.current?.contains(target) || menuRef.current?.contains(target)) {
        return;
      }
      setOpen(false);
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopPropagation();
        setOpen(false);
        triggerRef.current?.focus();
      }
    };
    document.addEventListener('mousedown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('mousedown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  }, [open]);

  const currentLabel = labelFor(value);

  return (
    <div className="lang-dropdown">
      <button
        ref={triggerRef}
        type="button"
        className="btn lang-trigger"
        aria-haspopup="listbox"
        aria-expanded={open}
        title={currentLabel}
        onClick={() => setOpen(prev => !prev)}
      >
        <span>{currentLabel}</span>
        <ChevronDownIcon />
      </button>
      {open &&
        pos &&
        createPortal(
          <div
            ref={menuRef}
            className="lang-menu"
            role="listbox"
            aria-label={t.languageLabel}
            style={{
              position: 'fixed',
              top: pos.top,
              left: pos.left,
              width: pos.width,
              maxHeight: pos.maxHeight,
              right: 'auto',
              zIndex: 80,
            }}
          >
            {LANGUAGE_OPTIONS.map(opt => {
              const label = labelFor(opt.code);
              const selected = opt.code === value;
              return (
                <button
                  key={opt.code}
                  type="button"
                  role="option"
                  aria-selected={selected}
                  title={label}
                  className="lang-option"
                  onClick={() => {
                    onChange(opt.code);
                    setOpen(false);
                    triggerRef.current?.focus();
                  }}
                >
                  <span>{label}</span>
                  {selected && <CheckIcon />}
                </button>
              );
            })}
          </div>,
          document.body,
        )}
    </div>
  );
}
