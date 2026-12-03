import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/messenger.dart';

import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'group view shows department headings and distinguishes channels on the phone',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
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
      await tester.tap(find.text('Группы'));
      await tester.pumpAndSettle();
      expect(find.text('Общее пространство'), findsOneWidget);
      expect(find.text('Операции'), findsOneWidget);
      expect(find.byIcon(Icons.campaign_outlined), findsOneWidget);
      await tester.tap(find.text('Новости'));
      await tester.pumpAndSettle();
      expect(chat.active, '#news');
      expect(find.text('Только для чтения'), findsOneWidget);
    },
  );
  testWidgets('global room scope must be chosen explicitly', (tester) async {
    final api = WorkspaceFixture(), chat = api.asUser('admin');
    addTearDown(chat.dispose);
    await chat.refreshDirectory();
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        home: Messenger(chat: chat, logout: () async {}),
      ),
    );
    await tester.tap(find.byTooltip('Новый диалог'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Создать комнату'));
    await tester.pumpAndSettle();
    final global = find.widgetWithText(ChoiceChip, 'Общее пространство');
    expect(tester.widget<ChoiceChip>(global).selected, isFalse);
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Название'),
      'Duty',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Адрес комнаты'),
      '#duty',
    );
    await tester.tap(find.text('Создать'));
    await tester.pumpAndSettle();
    expect(api.posts, isEmpty);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Создать'));
    await tester.pumpAndSettle();
    expect(api.posts.single.body, {
      'name': 'Duty',
      'channel': '#duty',
      'kind': 'chat',
      'department': null,
    });
  });
  for (final initialFailure in [true, false]) {
    testWidgets(
      'confirmed creation retries lookup only (directory error: $initialFailure)',
      (tester) async {
        final api = WorkspaceFixture(), chat = api.asUser('admin');
        addTearDown(chat.dispose);
        await chat.refreshDirectory();
        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(),
            home: Messenger(chat: chat, logout: () async {}),
          ),
        );
        await tester.tap(find.byTooltip('Новый диалог'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Создать комнату'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Название'),
          'Duty',
        );
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Адрес комнаты'),
          '#duty',
        );
        await tester.tap(find.widgetWithText(ChoiceChip, 'Общее пространство'));
        await tester.pumpAndSettle();
        if (initialFailure) api.onGet = (_, _) => throw StateError('offline');
        await tester.tap(find.text('Создать'));
        await tester.pumpAndSettle();
        final retry = find.text('Повторить поиск');
        expect(api.posts.length, 1);
        expect(retry, findsOneWidget);
        expect(find.textContaining('Комната #duty создана'), findsOneWidget);
        expect(find.text('Создать'), findsNothing);
        expect(chat.active, isNot('#duty'));
        api.onGet = null;
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(retry, findsOneWidget);
        if (initialFailure) {
          (api.directory['channels'] as List).add({
            ...api.posts.single.body,
            'canWrite': true,
          });
          await tester.tap(retry);
        } else {
          await tester.tap(find.text('Отмена'));
        }
        await tester.pumpAndSettle();
        expect(retry, findsNothing);
        expect(chat.active == '#duty', initialFailure);
        expect(api.posts.length, 1);
      },
    );
  }
  for (final role in ['member', 'moderator', 'admin']) {
    testWidgets(
      'phone directory groups rooms and restricts room creation: $role',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final api = WorkspaceFixture(), chat = api.asUser(role);
        addTearDown(chat.dispose);
        await chat.refreshDirectory();
        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(),
            home: Messenger(chat: chat, logout: () async {}),
          ),
        );
        await tester.tap(find.byTooltip('Новый диалог'));
        await tester.pumpAndSettle();
        expect(find.text('Общее пространство'), findsOneWidget);
        expect(find.text('Операции'), findsOneWidget);
        expect(find.text('Личные сообщения'), findsOneWidget);
        expect(
          find.text('Создать комнату'),
          role == 'member' ? findsNothing : findsOneWidget,
        );
        if (role != 'member') {
          await tester.tap(find.text('Создать комнату'));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.widgetWithText(TextFormField, 'Название'),
            'Дежурство',
          );
          await tester.enterText(
            find.widgetWithText(TextFormField, 'Адрес комнаты'),
            '#duty',
          );
          await tester.tap(find.text('Канал'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Операции'));
          await tester.pumpAndSettle();
          api.onPost = (path, body) {
            if (path == '/api/rooms') {
              (api.directory['channels'] as List).add({
                ...body,
                'canWrite': true,
              });
            }
            return {};
          };
          await tester.tap(find.text('Создать'));
          await tester.pumpAndSettle();
          expect(api.posts.first.body, {
            'channel': '#duty',
            'name': 'Дежурство',
            'kind': 'channel',
            'department': '#ops',
          });
          expect(chat.active, '#duty');
          expect(find.text('Дежурство'), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
}
