import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/messenger.dart';
import 'package:shifr_client/room_picker.dart';

import 'workspace_fixture.dart';

Future<Chat> startRoomForm(WidgetTester tester, WorkspaceFixture api) async {
  final chat = api.asUser('admin');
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
    'Sample',
  );
  await tester.enterText(
    find.widgetWithText(TextFormField, 'Адрес комнаты'),
    '#sample',
  );
  return chat;
}

void main() {
  testWidgets(
    'a form still being filled updates ambiguous labels, but not its selected channel',
    (tester) async {
      final api = WorkspaceFixture();
      final chat = await startRoomForm(tester, api);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
      await tester.pumpAndSettle();
      (api.directory['departments'] as List).add({
        'channel': '#west',
        'name': 'Операции',
      });
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      final selected = find.widgetWithText(ChoiceChip, 'Операции (#ops)');
      expect(selected, findsOneWidget);
      expect(tester.widget<ChoiceChip>(selected).selected, isTrue);
      expect(
        find.widgetWithText(ChoiceChip, 'Операции (#west)'),
        findsOneWidget,
      );
      expect(api.posts, isEmpty);
    },
  );
  testWidgets(
    'room submission freezes all fields, kind and audience until the request resolves',
    (tester) async {
      final api = WorkspaceFixture();
      final chat = await startRoomForm(tester, api);
      final result = Completer<Json>();
      api.onPost = (p, b) => result.future;
      await tester.tap(find.widgetWithText(ChoiceChip, 'Общее пространство'));
      await tester.tap(find.text('Создать'));
      await tester.pump();
      expect(api.posts.single.body, {
        'channel': '#sample',
        'name': 'Sample',
        'kind': 'chat',
        'department': null,
      });
      for (final field in tester.widgetList<TextFormField>(
        find.byType(TextFormField),
      )) {
        expect(
          field.enabled,
          isFalse,
          reason: 'room text must still describe the submitted room',
        );
      }
      for (final chip in tester.widgetList<ChoiceChip>(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(ChoiceChip),
        ),
      )) {
        expect(
          chip.onSelected,
          isNull,
          reason: 'room audience and kind cannot change in flight',
        );
      }
      await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
      await tester.tap(find.widgetWithText(ChoiceChip, 'Канал'));
      await tester.pump();
      expect(find.textContaining('видят все сотрудники'), findsOneWidget);
      expect(find.textContaining('пишут все участники'), findsOneWidget);
      result.completeError(const ClientError('Проверьте адрес.', 400));
      await tester.pumpAndSettle();
      expect(find.text('Проверьте адрес.'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Confirmed',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Адрес комнаты'),
        '#confirmed',
      );
      await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
      await tester.tap(find.widgetWithText(ChoiceChip, 'Канал'));
      api.onPost = (path, body) {
        (api.directory['channels'] as List).add({...body, 'canWrite': true});
        return {};
      };
      await tester.tap(find.text('Создать'));
      await tester.pumpAndSettle();
      expect(api.posts.last.body, {
        'channel': '#confirmed',
        'name': 'Confirmed',
        'kind': 'channel',
        'department': '#ops',
      });
      expect(chat.active, '#confirmed');
    },
  );

  testWidgets(
    'a pending room keeps its submitted department label across a directory refresh',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: ListenableBuilder(
            listenable: chat,
            builder: (_, _) => RoomEditor(chat: chat),
          ),
        ),
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Sample',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Адрес комнаты'),
        '#sample',
      );
      final pending = Completer<Json>();
      api.onPost = (p, b) => pending.future;
      await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
      await tester.tap(find.text('Создать'));
      await tester.pump();
      api.directory['departments'] = [
        {'channel': '#ops', 'name': 'Переименован'},
      ];
      await chat.refreshDirectory();

      await tester.pumpAndSettle();
      final chip = find.widgetWithText(ChoiceChip, 'Операции');
      expect(chip, findsOneWidget);
      expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
      expect(api.posts.single.body['department'], '#ops');
      pending.completeError(const ClientError('Не создана.', 400));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ChoiceChip, 'Переименован'), findsOneWidget);
    },
  );

  for (final change in ['role', 'scope', 'kind', 'name']) {
    testWidgets('confirmed room is not opened after a $change change', (
      tester,
    ) async {
      final api = WorkspaceFixture();
      final chat = await startRoomForm(tester, api);
      final result = Completer<Json>();
      api.onPost = (p, b) => result.future;
      await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
      await tester.tap(find.text('Создать'));
      await tester.pump();
      (api.directory['channels'] as List).add({
        ...api.posts.single.body,
        if (change == 'scope') 'department': null,
        if (change == 'kind') 'kind': 'channel',
        if (change == 'name') 'name': 'Different',
        'canWrite': true,
      });
      if (change == 'role') chat.user['role'] = 'member';
      result.complete({});
      await tester.pumpAndSettle();
      expect(chat.active, isNot('#sample'));
      expect(api.posts, hasLength(1));
      expect(find.textContaining('доступ', findRichText: true), findsWidgets);
    });
  }
}
