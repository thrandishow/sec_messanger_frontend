import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/activity_sheet.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/messenger.dart';

import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'scrolling through 50 incoming messages batches real receipts and their echoed invalidations',
    (tester) async {
      tester.view.physicalSize = const Size(390, 830);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = SocketFixture(), chat = api.asUser();
      final read = <int>{};
      try {
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        for (final channel in ['#team', '#news']) {
          await tester.pump(const Duration(milliseconds: 350));
          expect(api.socket.sent.last, {'type': 'join', 'channel': channel});
          api.socket.receive({...api.socket.sent.last, 'nickname': 'alice'});
        }
        chat.open('#team');
        await tester.pump();
        final t = chat.threads['#team']!;
        for (var id = 1; id <= 50; id++) {
          t.merge(msg(id));
        }
        api.posts.clear();
        api.onPost = (path, body) {
          final ids = (body['ids'] as List).cast<int>();
          if (path.endsWith('/read')) {
            final changed = ids.where(read.add).toList();
            scheduleMicrotask(
              () => api.socket.receive({
                'type': 'activity_changed',
                'ids': changed,
              }),
            );
            return {};
          }
          return {
            'messages': [
              for (final id in ids)
                {
                  'id': id,
                  'readCount': read.contains(id) ? 1 : 0,
                  'readByMe': read.contains(id),
                  'reactions': [],
                },
            ],
          };
        };
        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(),
            home: Messenger(chat: chat, logout: () async {}),
          ),
        );
        await tester.pumpAndSettle();
        final scroll = tester
            .widget<ListView>(find.byType(ListView))
            .controller!;
        var views = 0;
        for (var i = 0; i < 15; i++) {
          views++;
          await tester.pump(const Duration(seconds: 2));
          await tester.pumpAndSettle();
          if (scroll.offset == scroll.position.maxScrollExtent) break;
          scroll.jumpTo(
            math.min(scroll.offset + 480, scroll.position.maxScrollExtent),
          );
          await tester.pumpAndSettle();
        }
        final receipts = api.posts.where((c) => c.path.endsWith('/read'));
        final summaries = api.posts.where((c) => c.path.endsWith('/activity'));
        expect(read, {for (var id = 1; id <= 50; id++) id});
        expect(receipts.expand((c) => c.body['ids'] as List), hasLength(50));
        expect(
          receipts.length,
          lessThanOrEqualTo(2 * views),
          reason: 'cached and newly fetched rows may pass the dwell check in separate cohorts',
        );
        expect(
          api.posts.length,
          lessThanOrEqualTo(5 * views),
          reason: 'bounded requests across the entire reading session, including server echoes',
        );
        expect(
          summaries.length,
          lessThanOrEqualTo(3 * views),
          reason: 'initial summaries and post-commit invalidations are batched',
        );
        expect(t.activity.values.where((a) => a.readByMe), hasLength(50));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        chat.dispose();
      }
    },
  );

  testWidgets(
    'a second viewport does not duplicate a pending summary for a shared row',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      final held = Completer<Map<String, dynamic>>();
      try {
        await chat.refreshDirectory();
        chat.connected = true;
        chat.open('#team');
        await tester.pump();
        final t = chat.threads['#team']!
          ..merge(msg(1))
          ..merge(msg(2));
        api.onPost = (_, b) =>
            b['ids'].contains(1) ? held.future : {'messages': []};
        final first = chat.showViewport(t, {1}, readable: {});
        final second = chat.showViewport(t, {1, 2}, readable: {});
        held.complete({'messages': []});
        await Future.wait([first, second]);
        expect(api.posts.map((c) => c.body['ids']), [
          [1],
          [2],
        ]);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'opening a message detail joins the visible row summary already in flight',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      final held = Completer<Json>();
      try {
        await chat.refreshDirectory();
        chat.connected = true;
        chat.open('#team');
        await tester.pump();
        final t = chat.threads['#team']!..merge(msg(9));
        api.onGet = (_, _) => {'readers': [], 'reactions': []};
        api.onPost = (_, _) => held.future;
        final initial = chat.showViewport(t, {9}, readable: {});
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ActivitySheet(chat: chat, thread: t, id: 9),
            ),
          ),
        );
        expect(api.posts.map((call) => call.path), ['/api/messages/activity']);
        held.complete({
          'messages': [
            {'id': 9, 'readByMe': false, 'readCount': 0, 'reactions': []},
          ],
        });
        await initial;
        await tester.pumpAndSettle();
        expect(
          api.gets.where((p) => p == '/api/messages/9/activity'),
          hasLength(1),
        );
        expect(api.posts.where((p) => p.path.endsWith('/read')), isEmpty);
        expect(find.text('Пока никто не прочитал сообщение.'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        chat.dispose();
      }
    },
  );

  testWidgets(
    'read ACK and overlapping socket hints share one fresh authorized summary',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        await chat.start();
        await chat.refreshDirectory();
        chat.connected = true;
        chat.open('#team');
        await tester.pump();
        final t = chat.threads['#team']!
          ..merge(msg(1))
          ..merge(msg(2));
        final read = Completer<Map<String, dynamic>>();
        var committed = false;
        api.onPost = (path, body) => path.endsWith('/read')
            ? read.future
            : {
                'messages': [
                  for (final id in body['ids'])
                    {
                      'id': id,
                      'readByMe': committed && id == 1,
                      'readCount': committed ? 1 : 0,
                      'reactions': [],
                    },
                ],
              };
        await chat.showViewport(t, {1, 2}, readable: {});
        api.posts.clear();
        final marking = chat.showViewport(t, {1, 2}, readable: {1});
        await tester.pump();
        committed = true;
        api.socket.receive({
          'type': 'activity_changed',
          'ids': [1],
        });
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          api.posts.where((c) => c.path.endsWith('/activity')),
          isEmpty,
          reason: 'a slow local receipt ACK will already refresh this row',
        );
        api.socket.receive({
          'type': 'activity_changed',
          'ids': [1, 2],
        });
        read.complete({});
        await marking;
        api.socket.receive({
          'type': 'activity_changed',
          'ids': [2],
        });
        await tester.pump(const Duration(milliseconds: 200));
        final requests = api.posts.where((c) => c.path.endsWith('/activity'));
        expect(requests, hasLength(1));
        expect(requests.single.body['ids'], unorderedEquals([1, 2]));
        expect(t.activity[1]!.readByMe, isTrue);
        expect(t.activity[2]!.readCount, 1);
      } finally {
        chat.dispose();
      }
    },
  );

  for (final reconnect in [false, true]) {
    for (final status in [503, 429, 403]) {
      final denied = status == 403;
      final source = reconnect ? 'reconnect' : 'socket hint';
      testWidgets(
        denied
            ? 'offscreen cached activity stays hidden after forbidden $source refresh'
            : 'offscreen cached activity reloads on reentry after a $status from $source',
        (tester) async {
          final api = SocketFixture(), chat = api.asUser();
          try {
            api.directory['channels'] = [];
            api.history = {
              'messages': [msg(7, target: 'alice')],
              'nextBefore': 7,
            };
            await chat.start();
            api.socket.receive({'type': 'ready', 'nickname': 'alice'});
            await tester.pump();
            chat.open('bob');
            await tester.pump();
            final t = chat.threads['bob']!;
            var count = 1;
            int? failure;
            api.onPost = (_, body) {
              if (failure != null) throw ClientError('Unavailable', failure);
              return {
                'messages': [
                  for (final id in body['ids'])
                    {
                      'id': id,
                      'readCount': count,
                      'readByMe': true,
                      'reactions': [
                        {'emoji': '🔥', 'count': count, 'mine': false},
                      ],
                    },
                ],
              };
            };
            await chat.showViewport(t, {7});
            expect(t.activity[7]!.readCount, 1);
            expect(t.activity[7]!.reactions.single.count, 1);
            await chat.showViewport(t, {});
            count = 3;
            failure = status;
            if (reconnect) {
              await api.socket.close();
              await tester.pump();
              expect(chat.connected, isFalse);
              await chat.start();
              api.socket.receive({'type': 'ready', 'nickname': 'alice'});
            } else {
              api.socket.receive({
                'type': 'activity_changed',
                'ids': [7],
              });
            }
            await tester.pump(const Duration(milliseconds: 100));
            expect(api.posts, hasLength(2));
            if (denied) expect(t.activity[7], isNull);
            final insideCooldown = status == 429 && !reconnect;
            await tester.pump(Duration(seconds: insideCooldown ? 59 : 65));
            expect(api.posts, hasLength(2), reason: 'no polling unseen rows');
            if (!denied) failure = null;
            await chat.showViewport(t, {7});
            if (insideCooldown) {
              expect(api.posts, hasLength(2), reason: 'honor the cooldown');
              await tester.pump(const Duration(seconds: 1));
            }
            expect(t.activity[7]?.readCount, denied ? null : 3);
            expect(t.activity[7]?.reactions.single.count, denied ? null : 3);
            await tester.pump(const Duration(minutes: 2));
            expect(
              api.posts.map((c) => c.path),
              everyElement('/api/messages/activity'),
            );
            expect(api.posts.map((c) => c.body['ids']), [
              [7],
              [7],
              [7],
            ]);
            expect(chat.sessionActive, isTrue);
            expect(chat.active, 'bob');
            expect(t.before, 7);
          } finally {
            chat.dispose();
          }
        },
      );
    }
  }

  testWidgets(
    'hints and viewport changes share an in-flight summary and respect its 429 window',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        await chat.start();
        api.directory['channels'] = [];
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        chat.open('bob');
        final t = chat.threads['bob']!
          ..merge(msg(1, target: 'alice'))
          ..merge(msg(2, target: 'alice'));
        final held = Completer<Map<String, dynamic>>();
        api.onPost = (_, b) => api.posts.length == 1
            ? held.future
            : {
                'messages': [
                  for (final id in b['ids'])
                    {
                      'id': id,
                      'readCount': 0,
                      'readByMe': false,
                      'reactions': [],
                    },
                ],
              };
        final first = chat.showViewport(t, {1}, readable: {});
        api.socket.receive({
          'type': 'activity_changed',
          'ids': [1],
        });
        await tester.pump(const Duration(milliseconds: 250));
        expect(api.posts, hasLength(1));
        held.completeError(const ClientError('Wait', 429));
        await first;
        await chat.showViewport(t, {1, 2}, readable: {});
        api.socket.receive({
          'type': 'activity_changed',
          'ids': [1, 2],
        });
        await tester.pump(const Duration(seconds: 59));
        expect(api.posts, hasLength(1));
        await tester.pump(const Duration(seconds: 1));
        expect(api.posts, hasLength(2));
        expect(api.posts.last.body['ids'], unorderedEquals([1, 2]));
        expect(t.activity.keys, unorderedEquals([1, 2]));
        expect(api.posts.where((p) => p.path.endsWith('/read')), isEmpty);
      } finally {
        chat.dispose();
      }
    },
  );
}
