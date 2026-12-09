import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:shifr_client/design.dart';
import 'package:shifr_client/activity_sheet.dart';
import 'package:shifr_client/chat.dart';
import 'package:shifr_client/messenger.dart';

import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'a brief glimpse is not a read; continuously visible text earns a receipt after 550 ms',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      chat.active = '#team';
      final t = chat.threads['#team']!;
      t.merge(msg(1));
      api.onPost = (p, b) => p.endsWith('/read')
          ? {}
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
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Messenger(chat: chat, logout: () async {}),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(api.posts.where((p) => p.path.endsWith('/read')), isEmpty);
      t.merge(msg(2));
      chat.changed();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 251));
      await tester.pump();
      expect(
        api.posts
            .where((p) => p.path.endsWith('/read'))
            .expand((p) => p.body['ids'] as List),
        [1],
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(
        api.posts
            .where((p) => p.path.endsWith('/read'))
            .expand((p) => p.body['ids'] as List),
        [1, 2],
      );
    },
  );

  testWidgets(
    'resync keeps the open older message activity current outside the latest page',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      final t = chat.threads['#team']!;
      chat.active = t.target;
      for (var i = 1; i <= 70; i++) {
        t.merge(msg(i));
      }
      api.onGet = (path, _) => path == '/api/directory'
          ? api.directory
          : path == '/api/history'
          ? api.history
          : {'readers': [], 'reactions': []};
      api.onPost = (_, body) => {
        'messages': [
          for (final id in body['ids'])
            {'id': id, 'readCount': 0, 'readByMe': false, 'reactions': []},
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Scaffold(
            body: ActivitySheet(chat: chat, thread: t, id: 1),
          ),
        ),
      );
      await tester.pumpAndSettle();
      api.posts.clear();
      await chat.resynchronize();
      await tester.pumpAndSettle();
      expect(api.posts.expand((c) => c.body['ids'] as List), contains(1));
      expect(t.activity[1], isNotNull);
    },
  );

  testWidgets(
    'only foreground, unobscured, visible incoming bubbles generate receipts',
    (tester) async {
      tester.view.physicalSize = const Size(390, 630);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      final t = chat.threads['#team']!;
      chat.active = t.target;
      for (var i = 1; i <= 50; i++) {
        t.merge(msg(i, from: i == 50 ? 'alice' : 'bob'));
      }
      final read = <int>{};
      api.onPost = (path, body) {
        final ids = (body['ids'] as List).cast<int>();
        if (path.endsWith('/read')) {
          read.addAll(ids);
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
      await tester.pump(const Duration(milliseconds: 650));
      await tester.pumpAndSettle();
      expect(read, contains(49));
      expect(read, isNot(contains(50)), reason: 'own message');
      expect(read, isNot(contains(1)), reason: 'offscreen history');
      final before = Set.of(read);
      await tester.tap(find.byTooltip('Информация о чате'));
      await tester.pumpAndSettle();
      t.merge(msg(51));
      chat.changed();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      expect(read, before, reason: 'covered conversation');
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      expect(read, contains(51));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.merge(msg(52));
      chat.changed();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      expect(read, isNot(contains(52)));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      expect(read, contains(52));
      final history = tester.widget<ListView>(find.byType(ListView));
      history.controller!.jumpTo(history.controller!.position.maxScrollExtent);
      await tester.pumpAndSettle();
      // The first jump can refine the lazily estimated extent.
      history.controller!.jumpTo(history.controller!.position.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      expect(
        read,
        contains(1),
        reason: 'scrolling an old bubble into view produces its receipt',
      );
      final sent = api.posts
          .where((c) => c.path.endsWith('/read'))
          .expand((c) => (c.body['ids'] as List));
      expect(
        sent.toSet().length,
        sent.length,
        reason: 'no duplicate receipt while scrolling or refreshing',
      );
    },
  );

  testWidgets(
    'actions opened immediately fetch their own summary without issuing receipts under the sheet',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      final t = chat.threads['#news']!;
      chat.active = t.target;
      t.merge(msg(9, target: '#news'));
      api.onGet = (_, _) => {'readers': [], 'reactions': []};
      api.onPost = (_, _) => {
        'messages': [
          {'id': 9, 'readCount': 0, 'readByMe': false, 'reactions': []},
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Messenger(chat: chat, logout: () async {}),
        ),
      );
      await tester.tap(find.byTooltip('Действия с сообщением'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Добавить реакцию 👍'));
      await tester.pumpAndSettle();
      expect(
        api.posts.map((c) => c.path),
        contains('/api/messages/9/reaction'),
      );
      expect(
        api.posts.map((c) => c.path),
        isNot(contains('/api/messages/read')),
      );
    },
  );

  testWidgets(
    'read-only channel offers idempotent reactions and named activity details',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      final t = chat.threads['#news']!;
      chat.active = t.target;
      t.merge(msg(7, target: '#news', from: 'alice'));
      bool mine = true;
      api.onPost = (path, body) {
        if (path.endsWith('/reaction')) {
          mine = body['active'];
          return {};
        }
        return {
          'messages': [
            {
              'id': 7,
              'readCount': 1,
              'readByMe': false,
              'reactions': [
                if (mine) {'emoji': '👍', 'count': 1, 'mine': true},
              ],
            },
          ],
        };
      };
      api.onGet = (path, _) => path.endsWith('/activity')
          ? {
              'readers': [
                {'nickname': 'bob', 'readAt': '2026-01-02T03:04:00Z'},
              ],
              'reactions': [
                {
                  'emoji': '👍',
                  'users': [
                    {'nickname': 'alice'},
                  ],
                },
              ],
            }
          : <String, dynamic>{};
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Messenger(chat: chat, logout: () async {}),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Отправить'), findsNothing);
      await tester.tap(find.byTooltip('Действия с сообщением'));
      await tester.pumpAndSettle();
      expect(api.gets, contains('/api/messages/7/activity'));
      expect(find.text('bob'), findsOneWidget);
      expect(find.text('alice'), findsOneWidget);
      await tester.tap(find.byTooltip('Снять реакцию 👍'));
      await tester.pumpAndSettle();
      expect(
        api.posts.where((c) => c.path.endsWith('/reaction')).single.body,
        <String, dynamic>{'emoji': '👍', 'active': false},
      );
    },
  );
}
