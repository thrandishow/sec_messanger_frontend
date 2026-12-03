'use client';

import { useEffect, useLayoutEffect, useReducer, useState, type RefObject } from 'react';
import { Eye, SmilePlus } from 'lucide-react';
import { api, requestError } from '@/lib/api';
import { EngagementFeed, type ActivityDetail, type Summary } from '@/lib/engagement-feed';
import { observeMessages } from '@/lib/engagement-viewport';
import { Modal } from './modal';
import './message-engagement.css';

const EMOJI = [
  ['👍', 'Нравится'], ['❤️', 'Любовь'], ['😂', 'Смешно'], ['🎉', 'Поздравляю'],
  ['😮', 'Удивительно'], ['😢', 'Грустно'], ['🙏', 'Спасибо'], ['👎', 'Не нравится'],
  ['🔥', 'Огонь'], ['👀', 'Смотрю'], ['✅', 'Готово'], ['🤔', 'Думаю'],
] as const;

export function useMessageEngagement(list: RefObject<HTMLDivElement | null>, target: string) {
  const [, redraw] = useReducer((n: number) => n + 1, 0);
  const [feed, setFeed] = useState<EngagementFeed | null>(null);
  useLayoutEffect(() => {
    const root = list.current;
    if (!root) return;
    let viewport: ReturnType<typeof observeMessages> | undefined;
    const controller = new EngagementFeed(api, redraw, {
      beforeRead: () => viewport?.scan(),
      // Also refresh an open actor list when the local client has no socket yet.
      afterReaction: id => window.dispatchEvent(new CustomEvent('shifr:activity', { detail: [id] })),
    });
    viewport = observeMessages(root, (ids, readable) => controller.view(ids, readable));
    const update = (event: Event) => {
      const ids: unknown = (event as CustomEvent).detail;
      if (Array.isArray(ids)) controller.invalidate(ids);
    };
    const resync = () => { viewport?.scan(); controller.invalidate(); };
    window.addEventListener('shifr:activity', update); window.addEventListener('shifr:resync', resync);
    setFeed(controller);
    return () => {
      window.removeEventListener('shifr:activity', update); window.removeEventListener('shifr:resync', resync);
      viewport?.dispose(); controller.dispose();
    };
  }, [list, target]);
  return feed;
}

type Actions = { summary?: Summary; pending: boolean; onToggle: (emoji: string) => void };
export function EngagementBar({ summary, pending, onToggle, open }: Actions & { open: (button: HTMLButtonElement) => void }) {
  const readers = summary?.readCount;
  return <div className="engagement-bar" role="group" aria-label="Активность сообщения">
    {summary?.reactions.map(r => <button key={r.emoji} type="button" className="reaction-badge" aria-pressed={r.mine} disabled={pending}
      aria-label={`Реакция ${r.emoji}: ${r.count}`} onClick={() => onToggle(r.emoji)}><span aria-hidden="true">{r.emoji}</span> {r.count}</button>)}
    <button type="button" className="engagement-tool" aria-label="Добавить реакцию" title="Добавить реакцию" aria-haspopup="dialog" onClick={e => open(e.currentTarget)}><SmilePlus size={15} aria-hidden="true" /></button>
    <button type="button" className="engagement-tool receipt-pill" aria-label={`Кто прочитал: ${readers ?? 'загрузка'}`} title="Кто прочитал и когда" aria-haspopup="dialog" onClick={e => open(e.currentTarget)}>
      <Eye size={14} aria-hidden="true" /> <span>{readers ?? '—'}</span>
    </button>
  </div>;
}

const formatTime = new Intl.DateTimeFormat('ru-RU', { dateStyle: 'medium', timeStyle: 'medium' });
function useActivityDetail(id: number, retry: number) {
  const [data, setData] = useState<ActivityDetail | null>(null);
  const [error, setError] = useState('');
  useEffect(() => {
    const abort = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined, inFlight = false, dirty = false, next = 0;
    setError(''); setData(null);
    function refresh() {
      dirty = true;
      if (abort.signal.aborted || inFlight || timer !== undefined || document.hidden) return;
      timer = setTimeout(async () => {
        timer = undefined;
        if (document.hidden || abort.signal.aborted) return;
        dirty = false; inFlight = true; next = performance.now() + 1200;
        try {
          const detail = await api<ActivityDetail>(`/api/messages/${id}/activity`, undefined, abort.signal);
          if (!abort.signal.aborted) { setData(detail); setError(''); }
        } catch (e) {
          if (!abort.signal.aborted) { setData(null); setError(requestError(e)); }
        } finally { inFlight = false; if (dirty) refresh(); }
      }, Math.max(0, next - performance.now()));
    }
    const changed = (event: Event) => { const ids: unknown = (event as CustomEvent).detail; if (Array.isArray(ids) && ids.includes(id)) refresh(); };
    window.addEventListener('shifr:activity', changed); window.addEventListener('shifr:resync', refresh);
    document.addEventListener('visibilitychange', refresh); refresh();
    return () => {
      abort.abort(); clearTimeout(timer); window.removeEventListener('shifr:activity', changed); window.removeEventListener('shifr:resync', refresh);
      document.removeEventListener('visibilitychange', refresh);
    };
  }, [id, retry]);
  return { data, error };
}

export function EngagementDialog({ id, summary, pending, onToggle, onClose, reactionError }: Actions & {
  id: number; onClose: () => void; reactionError: string;
}) {
  const [retry, setRetry] = useState(0);
  const { data, error } = useActivityDetail(id, retry);
  return <Modal title="Активность сообщения" onClose={onClose}>
    <fieldset className="reaction-picker" disabled={pending || !summary}><legend>Ваша реакция</legend>
      <div>{EMOJI.map(([emoji, name]) => <button key={emoji} type="button" className="reaction-choice" aria-label={`${emoji} ${name}`} title={name}
        aria-pressed={summary?.reactions.some(r => r.emoji === emoji && r.mine) ?? false} onClick={() => onToggle(emoji)}>{emoji}</button>)}</div>
    </fieldset>
    {reactionError && <p className="form-error" role="alert">{reactionError}</p>}
    {error ? <div role="alert" className="engagement-warning">{error} <button type="button" onClick={() => setRetry(n => n + 1)}>Повторить</button></div>
      : !data ? <p className="modal-description" role="status">Загрузка активности…</p> : <>
        <section className="engagement-section"><h3>Прочитали · {data.readers.length}</h3>
          {data.readers.length ? <ul className="engagement-actors">{data.readers.map(reader => <li key={reader.nickname}><span>{reader.nickname}</span>
            <time dateTime={reader.readAt} title={reader.readAt}>{formatTime.format(new Date(reader.readAt))}</time></li>)}</ul> : <p>Пока никто не прочитал сообщение.</p>}
        </section>
        <section className="engagement-section"><h3>Реакции</h3>
          {data.reactions.length ? data.reactions.map(group => <div key={group.emoji} className="engagement-group"><h4>{group.emoji} · {group.users.length}</h4>
            <ul aria-label={`Выбрали ${group.emoji}`}>{group.users.map(u => <li key={u.nickname}>{u.nickname}</li>)}</ul></div>) : <p>Реакций пока нет.</p>}
        </section>
      </>}
  </Modal>;
}
