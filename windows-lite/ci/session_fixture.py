"""Per-login synthetic HTTPS sessions; one chat socket per account, not per cookie."""
import asyncio
import secrets

from aiohttp import web


class Sessions:
    def __init__(self, workspace):
        self.workspace = workspace
        self._committed = self.snapshot()
        self.tokens = {}
        self.sockets = {}

    def user(self, name):
        return next((u for u in self.workspace.users if u['nickname'] == name and u['active']), None)

    async def login(self, req):
        body = await req.json()
        user = self.user(body.get('nickname'))
        if not user or not self.workspace.accepts_password(user['id'], body.get('password')):
            return web.json_response({'error': 'INVALID_CREDENTIALS'}, status=401)
        token = secrets.token_urlsafe(24)
        self.tokens[token] = user['nickname']
        response = web.json_response({'user': user})
        response.set_cookie('shifr_session', token, secure=True, httponly=True)
        return response

    def snapshot(self):
        return {u['nickname']: (u['active'], u['role'], frozenset(u['departments']),
                                self.workspace.credential_revision(u['id'])) for u in self.workspace.users}

    def revoke_changes(self):
        # Compare successive commits, not a snapshot taken before awaiting a request body.
        previous, self._committed = self._committed, self.snapshot()
        changed = {n for n in previous if self._committed.get(n) != previous[n]}
        for token, name in list(self.tokens.items()):
            if name in changed:
                self.logout(token)

    def logout(self, token):
        name = self.tokens.pop(token, None)
        entry = self.sockets.get(name)
        if entry and entry[0] == token:
            del self.sockets[name]
            # Revocation precedes the HTTP acknowledgement, not its delivery to the writer.
            asyncio.create_task(entry[1].close())
