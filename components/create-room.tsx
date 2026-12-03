'use client';
import { useState, type FormEvent } from 'react';
import { api, requestError } from '@/lib/api';
import type { Department } from '@/lib/protocol';
import { roomScope } from '@/lib/room-form';
import { Modal } from './modal';

export function CreateRoom({ departments, onClose, onCreated }: {
  departments: Department[]; onClose: () => void; onCreated: (target: string) => Promise<void>;
}) {
  const [busy, setBusy] = useState(false), [error,setError] = useState('');
  const [created, setCreated] = useState<string | null>(null);
  async function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault(); if (busy) return;
    let target = created;
    setBusy(true); setError('');
    try {
      if (!target) {
        const data = new FormData(e.currentTarget), channel = '#'+String(data.get('slug')).trim();
        const department = roomScope(data.get('department'), departments);
        if (department === undefined) { setError('Выберите, кому будет видна комната.'); return; }
        await api('/api/rooms', {channel,name:String(data.get('name')).trim(),kind:data.get('kind'),department});
        target = channel; setCreated(target);
      }
      await onCreated(target);
    } catch (e) {
      setError(target ? 'Комната создана, но пока не видна в вашем каталоге. Проверьте подключение и доступ, затем нажмите «Открыть созданную комнату».' : requestError(e));
    } finally { setBusy(false); }
  }
  return <Modal title="Создать чат или канал" onClose={onClose}>
    <form onSubmit={submit}><fieldset disabled={busy || !!created} className="org-fields">
      <label className="field">Название<input name="name" autoFocus maxLength={80} required placeholder="Например, проектная группа" /></label>
      <label className="field">Адрес комнаты<input name="slug" pattern="[a-z0-9][a-z0-9_\-]{0,47}" maxLength={48} required placeholder="project-team" /></label>
      <label className="field">Тип комнаты<select name="kind"><option value="chat">Чат: пишут все участники</option><option value="channel">Канал: публикуют только автор и уполномоченные</option></select></label>
      <label className="field">Где разместить<select name="department" required defaultValue=""><option value="" disabled>Выберите, кто видит комнату</option><option value="__global__">Вне отделов: видят все сотрудники</option>
        {departments.map(d=><option key={d.channel} value={d.channel}>Отдел: {d.name}</option>)}</select></label>
    </fieldset>{error && <p className="form-error" role="alert">{error}</p>}
    <div className="modal-buttons"><button type="button" className="secondary-button" onClick={onClose}>Отмена</button><button type="submit" className="primary-button" disabled={busy}>{created ? 'Открыть созданную комнату' : 'Создать комнату'}</button></div></form>
  </Modal>;
}
