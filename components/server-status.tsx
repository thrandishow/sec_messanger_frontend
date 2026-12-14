import { useEffect, useState } from 'react';
import { QRCodeSVG } from 'qrcode.react';
import { api, ApiError, requestError } from '@/lib/api';

type Snapshot = {
  version: string;
  uptimeSeconds: number;
  address: string | null;
  certificateExpires: string | null;
  services: { postgres: boolean; broker: boolean; api: boolean };
};

function duration(seconds: number) {
  const days = Math.floor(seconds / 86400);
  const time = [3600, 60, 1].map((unit, i) => String(Math.floor(seconds / unit) % (i ? 60 : 24)).padStart(2, '0'));
  return `${days ? `${days} дн. ` : ''}${time.join(':')}`;
}

function Service({name, available}: {name: string; available: boolean}) {
  return <div><dt>{name}</dt><dd className={available ? 'probe-ok' : 'probe-failed'}>{available ? 'Доступен' : 'Нет ответа'}</dd></div>;
}

export function ServerStatus() {
  const [revision, refresh] = useState(0);
  const [data, setData] = useState<(Snapshot & {web: boolean; checked: string}) | null>(null);
  const [error, setError] = useState('');
  useEffect(() => {
    const controller = new AbortController();
    const {signal} = controller;
    const timer = setTimeout(() => controller.abort(), 8000);
    let mounted = true;
    setData(null);
    setError('');
    async function check() {
      try {
        const [snapshot, web] = await Promise.all([
          api<Snapshot>('/api/admin/status', undefined, signal),
          api<{status:string}>('/health/frontend', undefined, signal).then(r => r.status === 'ok', () => false),
        ]);
        if (mounted) setData({...snapshot, web, checked: new Date().toLocaleTimeString('ru-RU')});
      } catch (e) {
        if (mounted) setError(e instanceof ApiError && e.status === 404
          ? 'На сервере нет диагностики. Обновите API.' : requestError(e));
      } finally {
        clearTimeout(timer);
        controller.abort();
      }
    }
    void check();
    return () => { mounted = false; clearTimeout(timer); controller.abort(); };
  }, [revision]);
  const date = data?.certificateExpires ? new Date(data.certificateExpires) : null;
  const expiry = date && Number.isFinite(date.getTime()) ? date.toLocaleString('ru-RU') : 'Нет данных';
  return <section aria-label="Состояние сервера" className="server-status">
    <div className="status-toolbar">
      <span role="status">{data ? `Проверено в ${data.checked}` : error ? 'Проверка не удалась' : 'Проверяем службы…'}</span>
      <button type="button" className="secondary-button" disabled={!data && !error} onClick={() => refresh(n => n + 1)}>Обновить</button>
    </div>
    {error && <p className="form-error" role="alert">{error}</p>}
    {data && <>
      {data.address ? <div className="server-address">
        <div><strong>Адрес для подключения</strong><code>{data.address}</code>
          <small>QR-код открывает веб-версию. Для приложения нужны доступ к сети сервера и доверенный сертификат CA.</small>
        </div>
        <QRCodeSVG value={data.address} size={132} marginSize={4} level="M" role="img" aria-label="QR-код адреса сервера" />
      </div> : <p>Не удалось определить единственный адрес локальной сети. Проверьте конфигурацию сервера.</p>}
      <dl>
        <Service name="PostgreSQL" available={data.services.postgres} />
        <Service name="Rust Broker" available={data.services.broker} />
        <Service name="Rust API" available={data.services.api} />
        <Service name="Nginx" available={data.web} />
        <div><dt>Версия API</dt><dd>{data.version}</dd></div>
        <div><dt>Время работы API</dt><dd>{duration(data.uptimeSeconds)}</dd></div>
        <div><dt>Сертификат API до</dt><dd>{expiry}</dd></div>
      </dl>
      <p className="modal-description">Показана доступность на момент проверки. Состояние процессов на сервере: <code>./shifrctl status</code>.</p>
    </>}
  </section>;
}
