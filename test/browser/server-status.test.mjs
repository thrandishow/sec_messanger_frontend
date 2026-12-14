// Run after npm run build. Uses the acceptance suite's Playwright; no API, database or external origin.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFile } from 'node:fs/promises';
import { extname, resolve, sep } from 'node:path';
const require = createRequire(import.meta.url);
const { chromium, expect } = process.env.SHIFR_PLAYWRIGHT_MODULE ? require(`${process.env.SHIFR_PLAYWRIGHT_MODULE}/test`)
  : require(require.resolve('playwright/test', {paths:[process.cwd(), resolve('../project_back/test/browser')]}));
const origin = 'http://shifr.invalid';
const snapshot = { address:'https://192.168.1.12:8443', version:'0.1.0', uptimeSeconds:61,
  certificateExpires:'Dec 12 09:56:23 2027 GMT', services:{postgres:true,broker:false,api:true} };

test('admin status: QR, separate probes, refresh and loss of access', {timeout:25_000}, async t => {
  const browser = await chromium.launch({headless:true}); t.after(() => browser.close());
  const page = await browser.newPage({viewport:{width:1200,height:800}});
  const errors = []; page.on('pageerror', e => errors.push(e.message));
  const root = resolve(process.env.SHIFR_WEB_DIST ?? 'out');
  await readFile(resolve(root,'index.html'));
  let calls = 0;
  await page.routeWebSocket(/.*/, ws => ws.send(JSON.stringify({type:'ready',nickname:'alice'})));
  await page.route('**/*', async route => {
    const url = new URL(route.request().url()), path = url.pathname;
    if (url.origin !== origin) { errors.push('external request'); return route.abort(); }
    const reply = json => route.fulfill({json});
    if (path === '/api/auth/me') return reply({user:{id:'fixture',nickname:'alice',role:'admin',departments:[],department:null,active:1}});
    if (path === '/api/directory') return reply({channels:[],departments:[],conversations:[],users:[]});
    if (path === '/api/admin/users') return reply({users:[],departments:[]});
    if (path === '/health/frontend') return reply({status:'ok'});
    if (path === '/api/admin/status') return ++calls === 1 ? reply(snapshot) : route.fulfill({status:403,json:{error:'FORBIDDEN'}});
    if (path.startsWith('/api/')) return reply({messages:[]});
    const file = resolve(root, '.' + (path === '/' ? '/index.html' : path));
    if (!file.startsWith(root+sep)) return route.abort();
    try { return await route.fulfill({path:file, contentType:({'.js':'application/javascript','.css':'text/css','.html':'text/html'})[extname(file)]}); }
    catch { return route.fulfill({status:404}); }
  });
  await page.goto(origin);
  const click = name => page.getByRole('button',{name,exact:true}).click({timeout:4000});
  await click('Меню профиля'); await click('Управление и аудит');
  assert.equal(calls,0);
  await click('Состояние сервера');
  const panel = page.getByRole('region',{name:'Состояние сервера'});
  await expect(panel).toContainText(snapshot.address);
  await expect(panel).toContainText('2027');
  await expect(panel.getByText('Rust Broker').locator('..')).toContainText('Нет ответа');
  await expect(panel.getByText('Nginx').locator('..')).toContainText('Доступен');
  await expect(panel.getByRole('img')).toBeVisible();
  await page.setViewportSize({width:360,height:740});
  assert.ok(await page.locator('dialog').evaluate(el=>el.scrollWidth <= el.clientWidth));
  await click('Обновить');
  await expect(panel.getByRole('alert')).toBeVisible();
  await expect(panel.getByRole('img')).toHaveCount(0);
  await expect(panel).not.toContainText(snapshot.address);
  assert.deepEqual(errors,[]);
});
