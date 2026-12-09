"""Loopback-only HTTPS/WSS fixture for the release smoke test."""
import asyncio
import json
import os
import ssl
from pathlib import Path
from aiohttp import web
import trustme
from workspace_fixture import Workspace
from session_fixture import Sessions
workspace = Workspace()
sessions = Sessions(workspace)

root = Path(os.environ['SHIFR_FIXTURE_DIR'])
ca = trustme.CA()
ca.cert_pem.write_to_path(root / 'shifr-test-ca.crt')
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ca.issue_cert('localhost', '127.0.0.1').configure_cert(ctx)
reads = {}
joined = {}  # Socket identity, not nickname: a fresh login never inherits old subscriptions.
next_message_id = 43
def letter(i, author, text):
    return {'id': i, 'from': author, 'text': text, 'time': '2026-11-19T09:00:00Z'}

def rows(nickname):
    return [letter(1, 'colleague', 'Offscreen inspector-only 🦀')] + [
        letter(i, nickname, 'Own spacer ' + str(i)) for i in range(2, 42)
    ] + [letter(42, 'colleague', 'Test history 🙂 visible body')]


async def handler(req):
    if req.headers.get('Origin') != 'https://' + req.host:
        return web.json_response({'error': 'ORIGIN_DENIED'}, status=403)
    if req.path == '/api/auth/login':
        return await sessions.login(req)
    token = req.cookies.get('shifr_session')
    nickname = sessions.tokens.get(token)
    user = sessions.user(nickname)
    if not user:
        return web.json_response({'error':'UNAUTHORIZED'},status=401)
    if req.path == '/api/auth/me':
        return web.json_response({'user': user})
    if req.path == '/api/auth/logout':
        sessions.logout(token)
        return web.json_response({})
    if ((req.path.startswith('/api/admin/') and user['role'] != 'admin') or
            (req.method == 'POST' and req.path.startswith(('/api/rooms', '/api/resources/'))
             and user['role'] == 'member')):
        return web.json_response({'error': 'FORBIDDEN'}, status=403)
    read = reads.setdefault(nickname, set())
    response = await workspace.route(req, user)
    if response is not None:
        # GUI controls only the fixture's directory response, never the client.
        mode = root / 'room-directory-mode'
        if req.path == '/api/directory' and mode.exists():
            if mode.read_text(encoding='ascii').strip() == 'error':
                return web.json_response({'error':'UNAVAILABLE'}, status=503)
            catalog = json.loads(response.body)
            catalog['channels'] = [r for r in catalog['channels'] if r['channel'] != '#discuss']
            return web.json_response(catalog)
        if (req.method == 'POST' and response.status < 300 and
                req.path.startswith(('/api/rooms', '/api/admin/', '/api/resources/folders', '/api/resources/items'))):
            # The broker can deliver the writer's own invalidation BEFORE its HTTP ack.
            sessions.revoke_changes()
            if token not in sessions.tokens and (root/'hold-self-edit-ack').exists():
                # This mutation revoked its own caller. Only withhold the HTTP reply;
                # the ordinary identity endpoint and WSS close already see the commit.
                (root/'self-edit-committed').touch()
                for _ in range(1200):
                    if (root/'release-self-edit-ack').exists(): break
                    await asyncio.sleep(.05)
                else: raise RuntimeError('self-edit acknowledgement was never released')
            hint = 'resources_changed' if req.path.startswith('/api/resources/') else 'directory_changed'
            gate = 'hold-resource-hints' if hint == 'resources_changed' else 'hold-directory-hints'
            if not (root / gate).exists():
                for _, ws in list(sessions.sockets.values()):
                    await ws.send_json({'type': hint})
            if sessions.sockets: await asyncio.sleep(.2)
        (root/'workspace-ops.json').write_text(json.dumps(workspace.events),encoding='ascii')
        return response
    if req.path=='/api/history':
        while not (root / 'release-history').exists():
            await asyncio.sleep(.05)
        return web.json_response({'messages': rows(nickname) if req.query.get('target')=='#general' else [], 'nextBefore': None})
    if req.path == '/api/messages/read' and req.method == 'POST':
        data = await req.json()
        # Record the actual call (including duplicates and mistakes), not a deduplicated summary.
        with (root / 'receipts.jsonl').open('a', encoding='utf-8') as log:
            log.write(json.dumps(data) + '\n')
        read.update(data['ids'])
        return web.json_response({})
    if req.path == '/api/messages/activity' and req.method == 'POST':
        return web.json_response({'messages': [{'id': i, 'readByMe': i in read,
            'readCount': int(i in read), 'reactions': []} for i in (await req.json())['ids']]})
    if req.path in ('/api/messages/1/activity','/api/messages/42/activity') and req.method == 'GET':
        i = int(req.path.split('/')[3]); readers = [{'nickname':nickname,'readAt':'2026-11-19T10:00:00Z'}] if i in read else []
        return web.json_response({'readers': readers, 'reactions': []})
    if req.path!='/ws':raise web.HTTPNotFound()
    if nickname in sessions.sockets:
        return web.json_response({'error':'ALREADY_CONNECTED'}, status=409)
    global next_message_id
    ws = web.WebSocketResponse()
    sessions.sockets[nickname] = token, ws
    rooms = joined[ws] = set()

    def occupants(room):
        return {name: other for name, (_, other) in sessions.sockets.items()
                if room in joined.get(other, ())}

    async def broadcast(recipients, frame):
        for other in set(recipients):
            if not other.closed:
                await other.send_json(frame)

    try:
        await ws.prepare(req)
        await ws.send_json({'type':'ready','nickname':nickname})
        async for msg in ws:
            if sessions.tokens.get(token) != nickname: break
            data = msg.json()
            kind, room = data['type'], data.get('channel')
            if kind == 'ping':
                await ws.send_json({'type':'pong'})
            elif kind == 'join':
                if not any(r['channel'] == room and (not r['department'] or user['role'] == 'admin' or
                           r['department'] in user['departments']) for r in workspace.rooms):
                    await ws.send_json({'type':'error','code':'FORBIDDEN'})
                    continue
                if room not in rooms:
                    rooms.add(room)
                    await broadcast(occupants(room).values(), {'type':'join','channel':room,'nickname':nickname})
                await ws.send_json({'type':'names','channel':room,'members':[
                    {'nickname':name,'prefix':''} for name in sorted(occupants(room))]})
            elif kind == 'part' and room in rooms:
                await broadcast(occupants(room).values(), {'type':'part','channel':room,'nickname':nickname})
                rooms.remove(room)
            elif kind == 'message':
                target = data['target']
                if target.startswith('#') and target in rooms:
                    recipients = occupants(target).values()
                elif not target.startswith('#') and target in sessions.sockets:
                    recipients = (ws, sessions.sockets[target][1])
                else:
                    await ws.send_json({'type':'error','code':'NOT_JOINED' if target.startswith('#') else 'BROKER_RECIPIENT_OFFLINE'})
                    continue
                frame = dict(letter(next_message_id, nickname, data['text']), type='message', target=target)
                next_message_id += 1
                await broadcast(recipients, frame)
    finally:
        if sessions.sockets.get(nickname) == (token, ws):
            del sessions.sockets[nickname]
        joined.pop(ws, None)
        await broadcast([other for room in rooms for other in occupants(room).values()], {'type':'quit','nickname':nickname})
    return ws

async def main():
    # A *separate* plain loopback origin observes a real external-browser launch.
    # No app routes, sessions, global CA installation or external hosts here.
    async def guide(req):
        if req.match_info['name'] not in ('guide-v1', 'guide-v2'):
            raise web.HTTPNotFound()
        if req.cookies.get('shifr_session'):
            raise web.HTTPForbidden()
        with (root / 'browser-launches').open('a', encoding='ascii') as log:
            log.write(req.match_info['name'] + '\n')
        return web.Response(text='Synthetic guide', headers={'Cache-Control': 'no-store'})
    browser = web.Application()
    browser.router.add_get('/{name}', guide, allow_head=False)
    pages = web.AppRunner(browser, access_log=None)
    await pages.setup()
    await web.TCPSite(pages, '127.0.0.1', 0).start()
    (root / 'browser-port').write_text(str(pages.addresses[0][1]), encoding='ascii')
    app=web.Application()
    app.router.add_route('*','/{path:.*}',handler)
    runner=web.AppRunner(app)
    await runner.setup()
    site=web.TCPSite(runner,'127.0.0.1',0,ssl_context=ctx)
    await site.start()
    (root/'shifr-test-port').write_text(str(runner.addresses[0][1]),encoding='ascii')
    await asyncio.Event().wait()
asyncio.run(main())
