import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/activity_sheet.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/resources.dart';

import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'a cached DM stays usable while ready retries the initial directory without stale room joins',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        api.directory['conversations'] = ['bob'];
        await chat.refreshDirectory();
        chat.open('bob');
        await tester.pump();
        var attempts = 0;
        api.onGet = (path, _) {
          if (path == '/api/directory') {
            if (++attempts == 1) {
              throw const ClientError('Temporarily unavailable', 503);
            }
            return api.directory;
          }
          return {
            'messages': [msg(7, target: 'alice')],
            'nextBefore': null,
          };
        };
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        final t = chat.threads['bob']!..draft = 'DM';
        expect(
          t.messages.map((row) => row['id']),
          contains(7),
          reason: 'authorized DM history does not depend on room discovery',
        );
        expect(chat.canSend(t), isTrue);
        expect(chat.canSend(chat.threads['#team']!), isFalse);
        chat.send(t, t.draft);
        expect(api.socket.sent, [
          {'type': 'message', 'target': 'bob', 'text': 'DM'},
        ]);
        api.socket.receive({
          'type': 'message',
          ...msg(8, target: 'bob', from: 'alice'),
          'text': 'DM',
        });
        expect(t.draft, isEmpty);
        expect(attempts, 1);
        await tester.pump(const Duration(seconds: 2));
        expect(attempts, 2);
        expect(t.messages.map((row) => row['id']), contains(7));
        await tester.pump(const Duration(milliseconds: 350));
        expect(api.socket.sent.last, {'type': 'join', 'channel': '#team'});
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'a payload-free resources_changed notifies catalog observers without reloading directory, history or message activity',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        chat.open('#team');
        await tester.pump();
        final room = chat.threads['#team'];
        api.onGet = (p, _) =>
            p == '/api/resources' ? {'folders': [], 'items': []} : api.history;
        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(),
            home: Resources(chat: chat),
          ),
        );
        await tester.pumpAndSettle();
        expect(api.gets, contains('/api/resources'));
        api.gets.clear();
        api.posts.clear();
        api.socket.receive({'type': 'resources_changed'});
        await tester.pumpAndSettle();
        expect(api.gets, ['/api/resources']);
        expect(api.posts, isEmpty);
        expect(chat.threads['#team'], same(room));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        chat.dispose();
      }
    },
  );

  testWidgets(
    'a resource notification leaves an open message detail alone; a directory change still rechecks access',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        api.directory['channels'] = [];
        api.onGet = (path, _) => switch (path) {
          '/api/directory' => api.directory,
          '/api/history' => api.history,
          '/api/messages/9/activity' => {'readers': [], 'reactions': []},
          _ => throw StateError('unexpected fixture GET $path'),
        };
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        chat.open('bob');
        await tester.pump();
        final t = chat.threads['bob']!..merge(msg(9, target: 'alice'));
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ActivitySheet(chat: chat, thread: t, id: 9),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(api.gets, contains('/api/messages/9/activity'));
        api.gets.clear();
        api.posts.clear();
        api.socket.receive({'type': 'resources_changed'});
        await tester.pumpAndSettle();
        expect(api.gets, isEmpty);
        expect(api.posts, isEmpty);
        api.socket.receive({'type': 'directory_changed'});
        await tester.pumpAndSettle();
        expect(api.gets, ['/api/directory', '/api/messages/9/activity']);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        chat.dispose();
      }
    },
  );

  testWidgets(
    'initial directory retry honors a 429 window and stops after session expiry',
    (tester) async {
      final api = SocketFixture();
      var expired = 0, attempts = 0;
      final chat = api.asUser('member', () => expired++);
      try {
        api.onGet = (p, _) {
          if (p != '/api/directory') return api.history;
          attempts++;
          throw attempts == 1
              ? const ClientError('Wait', 429)
              : const ClientError('Expired', 401);
        };
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        // Server invalidations are hints, not permission to bypass Retry-After.
        api.socket.receive({'type': 'directory_changed'});
        api.socket.receive({'type': 'resync'});
        await tester.pump(const Duration(seconds: 59));
        expect(attempts, 1);
        await tester.pump(const Duration(seconds: 1));
        expect(expired, 1);
        expect(chat.sessionActive, isFalse);
        await tester.pump(const Duration(minutes: 2));
        expect(attempts, 2);
        expect(api.socket.sent, isEmpty);
      } finally {
        chat.dispose();
      }
    },
  );
}
