import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/messenger.dart';

import 'resource_concurrency_test.dart' show editRow, folder, item, showCatalog;
import 'room_form_safety_test.dart' show startRoomForm;
import 'workspace_fixture.dart';

const namedDepartments = [
  {'channel': '#east', 'name': 'Отдел'},
  {'channel': '#west', 'name': 'Отдел'},
  {'channel': '#ops', 'name': 'Операции'},
];

void main() {
  testWidgets(
    'same-name rooms in same-name departments open by the displayed channel',
    (tester) async {
      final api = WorkspaceFixture()
        ..directory['departments'] = namedDepartments;
      api.directory['channels'] = [
        for (final (channel, department) in [
          ('#east-room', '#east'),
          ('#west-room', '#west'),
        ])
          {
            'channel': channel,
            'department': department,
            'name': 'Планы',
            'kind': 'chat',
            'canWrite': true,
          },
      ];
      final chat = api.asUser();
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
      final picker = find.byType(AlertDialog);
      for (final direction in ['east', 'west']) {
        expect(
          find.descendant(
            of: picker,
            matching: find.text('Отдел (#$direction)'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: picker,
            matching: find.widgetWithText(ListTile, '#$direction-room · Чат'),
          ),
          findsOneWidget,
        );
      }
      await tester.tap(
        find.descendant(
          of: picker,
          matching: find.widgetWithText(ListTile, '#west-room · Чат'),
        ),
      );
      await tester.pumpAndSettle();
      expect(chat.active, '#west-room');
    },
  );
  testWidgets(
    'a submitted folder disables its scope choices until the create reply',
    (tester) async {
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {'folders': [], 'items': []},
      );
      final gate = Completer<Json>();
      api.onPost = (p, b) => gate.future;
      await tester.tap(find.byTooltip('Новая папка'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Планы',
      );
      await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
      await tester.tap(find.text('Сохранить'));
      await tester.pump();
      expect(api.posts.single.body['department'], '#ops');
      for (final chip in tester.widgetList<ChoiceChip>(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(ChoiceChip),
        ),
      )) {
        expect(chip.onSelected, isNull);
      }
      gate.completeError(const ClientError('Не создана.', 400));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Операции'))
            .onSelected,
        isNotNull,
      );
    },
  );
  testWidgets(
    'same-name folders in the same department identify the exact destination in the list and confirmation',
    (tester) async {
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {
          'folders': [
            folder('a', 'Source', 2),
            folder('one', 'Guide', 3, department: '#ops'),
            folder('two', 'Guide', 5, department: '#ops'),
          ],
          'items': [item(9, url: 'https://example.invalid/link')],
        },
      );
      expect(find.text('Guide (one)'), findsOneWidget);
      expect(find.text('Guide (two)'), findsOneWidget);
      await tester.tap(find.text('Source'));
      await tester.pumpAndSettle();
      await editRow(tester, 'Инструкция');
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Guide (two) · Операции').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.widgetWithText(AlertDialog, 'Подтвердить'),
          matching: find.textContaining('Папка: Guide (two)'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.posts.single.body['folderId'], 'two');
      expect(api.posts.single.body['expectedFolderRevision'], 5);
    },
  );
  testWidgets(
    'a department named like the global audience is still a distinct choice',
    (tester) async {
      final api = WorkspaceFixture()
        ..directory['departments'] = [
          {'channel': '#local', 'name': 'Общее пространство'},
        ];
      await startRoomForm(tester, api);
      expect(
        find.widgetWithText(ChoiceChip, 'Общее пространство'),
        findsOneWidget,
      );
      await tester.tap(
        find.widgetWithText(ChoiceChip, 'Общее пространство (#local)'),
      );
      api.onPost = (p, b) {
        (api.directory['channels'] as List).add({...b, 'canWrite': true});
        return {};
      };
      await tester.tap(find.text('Создать'));
      await tester.pumpAndSettle();
      expect(api.posts.single.body['department'], '#local');
    },
  );
  testWidgets(
    'room scopes distinguish equal display names while unique names stay short',
    (tester) async {
      final api = WorkspaceFixture()
        ..directory['departments'] = namedDepartments;
      await startRoomForm(tester, api);
      expect(find.widgetWithText(ChoiceChip, 'Операции'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'Отдел (#east)'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Отдел (#west)'));
      api.onPost = (p, b) {
        (api.directory['channels'] as List).add({...b, 'canWrite': true});
        return {};
      };
      await tester.tap(find.text('Создать'));
      await tester.pumpAndSettle();
      expect(api.posts.single.body['department'], '#west');
    },
  );

  testWidgets(
    'folder and destination choices, scope hints and confirmation retain duplicate addresses',
    (tester) async {
      final (:api, :chat) = await showCatalog(
        tester,
        () => {
          'folders': [
            folder('a', 'Source', 2, department: '#east'),
            folder('b', 'Target', 8, department: '#west'),
          ],
          'items': [item(9, url: 'https://example.invalid/guide')],
        },
      );
      api.directory['departments'] = namedDepartments;
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      await editRow(tester, 'Source');
      expect(find.widgetWithText(ChoiceChip, 'Операции'), findsOneWidget);
      expect(
        tester
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Отдел (#east)'),
            )
            .selected,
        isTrue,
      );
      await tester.tap(find.widgetWithText(ChoiceChip, 'Отдел (#west)'));
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.widgetWithText(AlertDialog, 'Подтвердить'),
          matching: find.textContaining('Отдел (#west)'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Не менять'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Source'));
      await tester.pumpAndSettle();
      await editRow(tester, 'Инструкция');
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Target · Отдел (#west)').last);
      await tester.pumpAndSettle();
      expect(find.text('Кому доступно: Отдел (#west)'), findsOneWidget);
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.widgetWithText(AlertDialog, 'Подтвердить'),
          matching: find.textContaining('Отдел (#west)'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.posts.single.body['folderId'], 'b');
      expect(api.posts.single.body['expectedFolderRevision'], 8);
    },
  );
}
