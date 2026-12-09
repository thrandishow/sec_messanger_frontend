import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/messenger.dart';

import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'a visible participant list drops a revoked room instead of opening a stale profile',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      final t = chat.threads['#team']!;
      chat.active = t.target;
      t.members.add('old_member');
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Messenger(chat: chat, logout: () async {}),
        ),
      );
      await tester.tap(find.byTooltip('Информация о чате'));
      await tester.pumpAndSettle();
      expect(find.text('old_member'), findsOneWidget);
      api.directory['channels'] = [];
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      expect(find.text('old_member'), findsNothing);
    },
  );

  testWidgets(
    'profile privacy, search reset, byte limit and returning to newest message',
    (tester) async {
      tester.view.physicalSize = const Size(390, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Messenger(chat: chat, logout: () async {}),
        ),
      );
      await tester.tap(find.byTooltip('Меню аккаунта'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('О приватности'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Сервер обрабатывает текст сообщений'),
        findsOneWidget,
      );
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Поиск чатов'),
        'нет',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Очистить поиск'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Команда'));
      await tester.pumpAndSettle();
      chat.connected = true;
      final t = chat.threads['#team']!..joined = true;
      for (var i = 1; i <= 30; i++) {
        t.merge(msg(i, from: 'alice'));
      }
      chat.changed();
      await tester.pumpAndSettle();
      final input = find.widgetWithText(TextField, 'Сообщение');
      await tester.enterText(input, 'я' * 176);
      await tester.pump();
      expect(find.textContaining('352 / 350 байт'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == 'Отправить',
              ),
            )
            .onPressed,
        isNull,
      );
      await tester.enterText(input, 'ок');
      await tester.pump();
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == 'Отправить',
              ),
            )
            .onPressed,
        isNotNull,
      );
      final list = tester.widget<ListView>(find.byType(ListView));
      list.controller!.jumpTo(800);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('К последнему сообщению'));
      await tester.pumpAndSettle();
      expect(list.controller!.offset, 0);
    },
  );

  for (final width in [390.0, 800.0, 1280.0]) {
    testWidgets(
      'browse scopes, direct-only search and open a typed nickname at $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 840);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final api = WorkspaceFixture(), chat = api.asUser();
        addTearDown(chat.dispose);
        api.directory['conversations'] = ['bob'];
        await chat.refreshDirectory();
        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(),
            home: Messenger(chat: chat, logout: () async {}),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Операции'), findsOneWidget);
        await tester.tap(find.text('Личные'));
        await tester.pumpAndSettle();
        expect(find.text('Команда'), findsNothing);
        expect(find.text('bob'), findsOneWidget);
        await tester.tap(find.byTooltip('Новый диалог'));
        await tester.pumpAndSettle();
        final search = find.widgetWithText(TextField, 'Имя или название');
        await tester.enterText(search, 'ALICE');
        await tester.pumpAndSettle();
        expect(find.text('Написать alice'), findsNothing);
        await tester.enterText(search, '  OLGA  ');
        await tester.pumpAndSettle();
        await tester.tap(find.text('Написать olga'));
        await tester.pumpAndSettle();
        expect(chat.active, 'olga');
        await tester.tap(find.byTooltip('Информация о чате'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Закрыть диалог'));
        await tester.pumpAndSettle();
        expect(chat.active, 'olga');
        await tester.tap(find.text('Отмена'));
        await tester.pumpAndSettle();
        expect(chat.active, 'olga');
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'tap receipt count, toggle a reaction and message its author in a read-only channel',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      chat.active = '#news';
      final t = chat.threads['#news']!;
      t.merge(msg(5, target: '#news'));
      var mine = false;
      api.onPost = (path, body) {
        if (path.endsWith('/reaction')) {
          mine = body['active'];
          return {};
        }
        return {
          'messages': [
            {
              'id': 5,
              'readCount': 0,
              'readByMe': true,
              'reactions': [
                {'emoji': '👍', 'mine': mine, 'count': mine ? 2 : 1},
              ],
            },
          ],
        };
      };
      api.onGet = (path, _) => path.endsWith('/activity')
          ? {'readers': [], 'reactions': []}
          : api.history;
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Messenger(chat: chat, logout: () async {}),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      await tester.tap(find.text('👍 1'));
      await tester.pumpAndSettle();
      expect(api.posts.lastWhere((p) => p.path.endsWith('/reaction')).body, {
        'emoji': '👍',
        'active': true,
      });
      await tester.tap(find.byTooltip('Кто прочитал: 0'));
      await tester.pumpAndSettle();
      expect(find.text('Пока никто не прочитал сообщение.'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Написать bob'));
      await tester.pumpAndSettle();
      expect(chat.active, 'bob');
    },
  );
}
