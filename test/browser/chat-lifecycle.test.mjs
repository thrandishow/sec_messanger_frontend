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
const room = channel => ({channel, name:channel.slice(1), kind:'chat', department:null, canWrite:true});
const msg = (id, text) => ({id, from:'bob', text, time:'2026-01-01T10:00:00Z'});
async function app(t, rooms = ['#general'], auto = false) {
  const browser = await chromium.launch({channel:'chromium', headless:true}); t.after(() => browser.close());
  const context = await browser.newContext({serviceWorkers:'block', viewport:{width:1200,height:800}});
  const page = await context.newPage();
  const me = {id:'fixture', nickname:'alice', role:'member', departments:[], department:null, active:1};
  const f = {history:[msg(1,'initial snapshot')], pages:new Map(), peers:Array.from({length:65}, (_,i) => `peer${i}`), rooms, lists:0, heads:0, failHistory:false, commands:[], auto};
  const socket = Promise.withResolvers();
  const problems = []; page.on('pageerror', e => problems.push(e.message)); t.after(() => assert.deepEqual(problems, []));
  await context.routeWebSocket(/.*/, ws => {
    if (ws.url() !== 'ws://shifr.invalid/ws') { ws.close(); return; }
    socket.resolve(ws);
    ws.onMessage(data => {
      const c = JSON.parse(data); f.commands.push(c);
      if (f.auto && (c.type === 'join' || c.type === 'part')) ws.send(JSON.stringify({...c,nickname:'alice'}));
    });
    ws.send(JSON.stringify({type:'ready',nickname:'alice'}));
  });
  const root = resolve(process.env.SHIFR_WEB_DIST ?? 'out');
  await context.route('**/*', async route => {
    const url = new URL(route.request().url()), path = url.pathname;
    if (url.origin !== origin) return route.abort('blockedbyclient');
    if (path === '/api/auth/me') return route.fulfill({json:{user:me}});
    if (path === '/api/directory') { f.lists++; return route.fulfill({json:{channels:f.rooms.map(room), departments:[], conversations:f.peers, users:[]}}); }
    if (path === '/api/history') {
      if (url.searchParams.get('target') === '#general') { f.heads++; if (f.failHistory) return route.fulfill({status:503, json:{error:'STORAGE_ERROR'}}); }
      const target = url.searchParams.get('target');
      return route.fulfill({json:{messages:target === '#general' ? f.history : f.pages.get(target) ?? [], nextBefore:null}});
    }
    if (path.startsWith('/api/messages/')) return route.fulfill({json:{messages:[]}});
    if (path.startsWith('/api/')) return route.fulfill({status:404});
    const file = resolve(root, '.' + (path === '/' ? '/index.html' : path));
    if (!file.startsWith(root+sep)) return route.abort();
    try { return await route.fulfill({path:file, contentType:({'.js':'application/javascript','.css':'text/css','.html':'text/html'})[extname(file)]}); }
    catch { return route.fulfill({status:404}); }
  });
  await readFile(resolve(root,'index.html')); // Fail immediately on a missing static build.
  await page.goto(origin);
  const ws = await socket.promise;
  const emit = event => ws.send(JSON.stringify(event));
  const nav = page.getByRole('navigation', {name:'Диалоги'});
  const thread = name => nav.getByRole('button').filter({has:page.getByText(name,{exact:true})});
  await expect(thread('general')).toBeVisible();
  return {f,page,emit,thread};
}

test('app: rejected JOIN retries, NAMES-only confirmation fills the history gap, and an HTTP error leaves the in-flight send alone', {timeout:25_000}, async t => {
  const {f, page, emit} = await app(t);
  const joins = () => f.commands.filter(c => c.type === 'join').length;
  await expect.poll(joins).toBe(1);
  await expect(page.getByRole('log').getByText('initial snapshot')).toBeVisible();
  emit({type:'error',code:'BROKER_ROOM_FULL',message:'full'});
  await expect.poll(joins).toBe(2);
  f.history = [...f.history,msg(2,'committed before subscribing')];
  emit({type:'names',channel:'#general',members:[{nickname:'alice',prefix:''}]});
  await expect(page.getByRole('log').getByText('committed before subscribing')).toBeVisible();
  const input = page.getByRole('textbox',{name:'Сообщение',exact:true});
  await input.fill('awaiting echo'); await input.press('Enter');
  await expect.poll(() => f.commands.filter(c => c.type === 'message').length).toBe(1);
  const before = f.heads; f.failHistory = true; emit({type:'resync'});
  await expect.poll(() => f.heads).toBeGreaterThan(before);
  await expect(page.getByRole('main').getByRole('alert')).toContainText('сохранить сообщение');
  await expect(input).toBeDisabled(); await expect(input).toHaveValue('awaiting echo');
  emit({...msg(3,'awaiting echo'), type:'message', target:'#general', from:'alice'});
  await expect(input).toHaveValue('');
});

test('app: closed room remains in New Chat but not in sidebar; historical peers do not swallow new DMs or reopen closed ones', {timeout:25_000}, async t => {
  const {f, page, emit, thread} = await app(t, ['#general','#quiet'], true);
  async function closeCurrent(button) {
    await page.getByRole('button',{name:'Меню чата'}).click();
    await page.getByRole('dialog').getByRole('button',{name:button,exact:true}).click();
    await page.getByRole('dialog').getByRole('button',{name:button === 'Покинуть группу' ? 'Покинуть':'Закрыть',exact:true}).click();
  }
  await thread('quiet').click(); await closeCurrent('Покинуть группу');
  await thread('peer0').click(); await closeCurrent('Закрыть диалог');
  assert.equal(await thread('quiet').count(),0); assert.equal(await thread('peer0').count(),0);
  const before=f.lists; emit({type:'directory_changed'}); await expect.poll(() => f.lists).toBeGreaterThan(before);
  // Inclusion of a genuinely new peer gives a positive processing barrier after the invalidation.
  emit({...msg(9,'new arrival'),type:'message',from:'brandnew',target:'alice'});
  await expect(thread('brandnew').getByLabel('Непрочитанных: 1')).toBeVisible();
  await expect(thread('peer0')).toHaveCount(0); await expect(thread('quiet')).toHaveCount(0);
  await page.getByRole('button',{name:'Новый чат'}).click();
  await page.getByRole('dialog').getByRole('button').filter({hasText:'#quiet'}).click();
  await expect(thread('quiet')).toBeVisible();
  emit({...msg(10,'new message since closing'),type:'message',from:'peer0',target:'alice'});
  await expect(thread('peer0').getByLabel('Непрочитанных: 1')).toBeVisible();
});

test('app: at capacity, a failed PART retries, reselecting during PART reacquires the room before sending, and the next self-JOIN repairs history', {timeout:40_000}, async t => {
  const {f, page, emit, thread} = await app(t, ['#general', ...Array.from({length:20},(_,i) => `#r${i+1}`)], true);
  const count = (type, channel) => f.commands.filter(c => c.type === type && (!channel || c.channel === channel)).length;
  await expect.poll(() => count('join'), {timeout:15_000}).toBe(20);
  f.auto = false;
  await thread('r20').click();
  await expect.poll(() => count('part','#r19')).toBe(1);
  emit({type:'error',code:'NOT_READY',message:'temporary PART failure'});
  await expect.poll(() => count('part','#r19')).toBe(2);
  assert.equal(count('join','#r20'), 0);
  await thread('r19').click();
  const input = page.getByRole('textbox',{name:'Сообщение',exact:true});
  await input.fill('send after reopening'); await input.press('Enter');
  assert.equal(count('message'), 0);
  emit({type:'part',channel:'#r19',nickname:'alice'});
  await expect.poll(() => count('join','#r19')).toBe(2);
  assert.equal(count('message'), 0);
  emit({type:'names',channel:'#r19',members:[{nickname:'alice',prefix:''}]});
  await expect.poll(() => count('message')).toBe(1);
  emit({...msg(7,'send after reopening'),type:'message',from:'alice',target:'#r19'});
  await expect(input).toHaveValue('');
  await thread('r20').click();
  await expect.poll(() => count('part','#r19')).toBe(3);
  emit({type:'part',channel:'#r19',nickname:'alice'});
  await expect.poll(() => count('join','#r20')).toBe(1);
  f.pages.set('#r20',[msg(11,'persisted while switching slots')]);
  emit({type:'join',channel:'#r20',nickname:'alice'});
  await expect(page.getByRole('log').getByText('persisted while switching slots')).toBeVisible();
});

test('app: the open resource library drops invalidated links and ignores obsolete lookups', {timeout:25_000}, async t => {
  const {page, emit} = await app(t);
  // Hold resource responses independently of AbortSignal, including after unmount.
  await page.evaluate(() => {
    const fetch = window.fetch.bind(window);
    window.resourceReads = [];
    window.fetch = (input, init) => new URL(input, location.href).pathname === '/api/resources'
      ? new Promise(resolve => window.resourceReads.push(resolve)) : fetch(input, init);
  });
  const open = async () => {
    await page.getByRole('button',{name:'Меню профиля'}).click();
    await page.getByRole('button',{name:'Полезные ресурсы'}).click();
  };
  const reads = () => page.evaluate(() => window.resourceReads.length);
  async function reply(index, title, status = 200) {
    await page.evaluate(async ([i,title,status]) => {
      const folder = {id:'f',revision:1,name:'Documents',department:null,position:0};
      const item = {id:'i',revision:1,folderId:'f',title,description:'',tags:[],type:'link',url:'https://example.invalid/info',file:null,position:0,created_at:0};
      window.resourceReads[i](Response.json(status === 200 ? {folders:[folder],items:[item]} : {error:'UNAVAILABLE'}, {status}));
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    }, [index,title,status]);
  }
  await open(); await expect.poll(reads).toBe(1);
  await reply(0,'Visible bulletin');
  const dialog = page.getByRole('dialog'), link = dialog.getByRole('link');
  await dialog.getByRole('searchbox').fill('bulletin');
  await expect(link).toHaveText('Visible bulletin');
  emit({type:'directory_changed'});
  await expect(dialog.locator('article, a[href]')).toHaveCount(0);
  await expect.poll(reads).toBe(2);
  emit({type:'resync'}); await expect.poll(reads).toBe(3);
  await reply(2,'',503); await expect(dialog.getByRole('alert')).toBeVisible();
  await reply(1,'Obsolete bulletin'); await expect(link).toHaveCount(0);
  await dialog.getByRole('button',{name:'Повторить загрузку'}).click(); await expect.poll(reads).toBe(4);
  await dialog.getByRole('button',{name:'Закрыть окно'}).click();
  await open(); await expect.poll(reads).toBe(5); await reply(4,'Current bulletin');
  await expect(link).toHaveText('Current bulletin');
  await dialog.getByRole('searchbox').fill('Current');
  await reply(3,'Obsolete bulletin'); await expect(link).toHaveText('Current bulletin');
  emit({type:'resync'}); await expect(link).toHaveCount(0); await expect.poll(reads).toBe(6);
  await reply(5,'Current replacement'); await expect(link).toHaveText('Current replacement');
  await expect(dialog.getByRole('searchbox')).toHaveValue('Current');
});
