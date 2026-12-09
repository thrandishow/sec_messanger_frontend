import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';

import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'a newly created room appears on a later catalog page without another POST or tap',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      final target = await chat.createRoom('#later', 'Позже', 'chat', null);
      var reads = 0;
      api.onGet = (_, _) => ++reads < 2
          ? api.directory
          : {
              ...api.directory,
              'channels': [
                ...api.directory['channels'],
                {...api.posts.single.body, 'canWrite': true},
              ],
            };
      final result = chat.discoverCreatedRoom(target);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(await result, isTrue);
      expect(api.posts, hasLength(1));
      expect(reads, 2);
    },
  );

  testWidgets(
    'a rate-limited visible activity summary retries without prematurely sending read',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      await chat.refreshDirectory();
      chat.active = '#team';
      chat.connected = true;
      final t = chat.threads['#team']!;
      t.merge(msg(5));
      var attempts = 0;
      api.onPost = (p, b) {
        if (++attempts == 1) throw const ClientError('Лимит', 429);
        return {
          'messages': [
            {'id': 5, 'readCount': 0, 'readByMe': false, 'reactions': []},
          ],
        };
      };
      try {
        await chat.showViewport(t, {5}, readable: {});
        await tester.pump(const Duration(seconds: 59));
        expect(attempts, 1);
        await tester.pump(const Duration(seconds: 1));
        expect(attempts, 2);
        expect(t.activity[5], isNotNull);
        expect(api.posts.where((p) => p.path.endsWith('/read')), isEmpty);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'reconnect bridges missing pages without rewinding older history pagination',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      chat.active = '#team';
      final t = chat.threads['#team']!;
      var phase = 0;
      final cursors = <String?>[];
      api.onGet = (p, q) {
        if (p == '/api/directory') return api.directory;
        final before = q?['before'];
        cursors.add(before);
        final (ids, next) = switch ((phase, before)) {
          (0, null) => ([10, 11], 10),
          (0, '10') => ([8, 9], 8),
          (1, null) => ([15, 16], 15),
          (1, '15') => ([13, 14], 13),
          (1, '13') => ([11, 12], 11),
          _ => throw StateError('unexpected cursor: $before'),
        };
        return {
          'messages': [for (final id in ids) msg(id)],
          'nextBefore': next,
        };
      };
      await chat.history(t);
      await chat.history(t, older: true);
      expect(t.before, 8);
      phase = 1;
      t.merge(msg(17));
      await chat.resynchronize();
      expect(cursors, [null, '10', null, '15', '13']);
      expect(t.before, 8);
      expect(t.messages.map((m) => m['id']), [
        8,
        9,
        10,
        11,
        12,
        13,
        14,
        15,
        16,
        17,
      ]);
    },
  );

  testWidgets(
    'a reconnect refreshes activity even when the visible rows did not change',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.open('#team');
      await tester.pump();
      api.history = {
        'messages': [msg(51)],
        'nextBefore': null,
      };
      await chat.start();
      api.socket.receive({'type': 'ready', 'nickname': 'alice'});
      await tester.pump();
      expect(
        api.posts
            .where((c) => c.path == '/api/messages/activity')
            .map((c) => c.body['ids']),
        [
          [51],
        ],
      );
      // Finish the existing paced broker join loop in virtual time.
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump(const Duration(milliseconds: 260));
    },
  );
  testWidgets('created room lookup follows a newer WS directory request', (
    tester,
  ) async {
    final api = SocketFixture(), chat = api.asUser('moderator');
    addTearDown(chat.dispose);
    await chat.start();
    await chat.refreshDirectory();
    final older = Completer<Json>(), newer = Completer<Json>();
    var n = 0;
    api.onGet = (path, _) => path == '/api/history'
        ? api.history
        : ++n == 1
        ? older.future
        : newer.future;
    final target = await chat.createRoom('#duty', 'Duty', 'chat', '#ops');
    final discovered = chat.discoverCreatedRoom(target);
    await tester.pump();
    api.socket.receive({'type': 'directory_changed'});
    await tester.pump();
    older.complete(api.directory);
    await tester.pump();
    (api.directory['channels'] as List).add({
      'channel': '#duty',
      'name': 'Duty',
      'kind': 'chat',
      'department': '#ops',
      'canWrite': true,
    });
    newer.complete(api.directory);
    expect(await discovered, isTrue);
    expect(chat.rooms.containsKey(target), isTrue);
  });
  testWidgets('late summary cannot mark a hidden or switched thread as read', (
    tester,
  ) async {
    final api = WorkspaceFixture(), chat = api.asUser();
    addTearDown(chat.dispose);
    await chat.refreshDirectory();
    chat.connected = true;
    chat.open('#team');
    final t = chat.threads['#team']!;
    t.merge(msg(42));
    await tester.pump();
    final slow = Completer<Json>();
    api.onPost = (_, _) => slow.future;
    final visible = chat.showViewport(t, {42});
    chat.open('#news');
    chat.open('#team');
    await tester.pump();
    slow.complete({
      'messages': [
        {'id': 42, 'readByMe': false, 'readCount': 0, 'reactions': []},
      ],
    });
    await visible;
    expect(t.activity, isEmpty);
    expect(api.posts.where((c) => c.path.endsWith('/read')), isEmpty);
  });
}
