import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/organization.dart';

import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'resource invalidation and revoked sessions discard stale in-flight catalogs',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      final stale = Completer<Json>();
      var loads = 0;
      api.onGet = (path, _) => path == '/api/directory'
          ? api.directory
          : ++loads == 1
          ? stale.future
          : {
              'folders': [],
              'items': [],
              'files': [
                {'id': 'new', 'name': 'Актуальный файл', 'size': 1},
              ],
            };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      expect(find.text('Актуальный файл'), findsOneWidget);
      stale.complete({
        'folders': [],
        'items': [],
        'files': [
          {'id': 'old', 'name': 'Старый файл', 'size': 1},
        ],
      });
      await tester.pumpAndSettle();
      expect(find.text('Старый файл'), findsNothing);
      api.onUnauthorized!();
      await tester.pumpAndSettle();
      expect(
        find.text('Актуальный файл'),
        findsNothing,
        reason: 'do not wait for keychain cleanup to hide an expired catalog',
      );
    },
  );

  testWidgets(
    'phone resources browse folders, search metadata, and keep legacy documents',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      api.onGet = (_, _) => {
        'folders': [
          {
            'id': 'f',
            'name': 'Справочник',
            'department': '#ops',
            'position': 0,
          },
        ],
        'items': [
          {
            'id': 'r',
            'folderId': 'f',
            'title': 'Инструкция',
            'description': 'Для новичков',
            'type': 'link',
            'tags': ['старт'],
            'position': 0,
            'url': 'https://example.invalid/guide',
            'file': null,
          },
        ],
        'files': [
          {'id': 'old', 'name': 'Архив.pdf', 'size': 20},
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Справочник'), findsOneWidget);
      expect(find.text('Архив.pdf'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, 'Поиск по ресурсам'),
        'старт',
      );
      await tester.pumpAndSettle();
      expect(find.text('Инструкция'), findsOneWidget);
      expect(find.text('Архив.pdf'), findsNothing);
      expect(find.byTooltip('Новая папка'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'moderator can add a scoped folder and publish a link inside it',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('moderator');
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      final folders = <Map<String, dynamic>>[];
      api.onGet = (path, _) => path == '/api/directory'
          ? api.directory
          : {'folders': folders, 'items': [], 'files': []};
      api.onPost = (path, body) {
        if (path == '/api/resources/folders') {
          folders.add({'id': 'f1', 'revision': 7, ...body});
        }
        return {};
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Новая папка'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Памятки',
      );
      await tester.tap(find.text('Операции'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.first.body, {
        'name': 'Памятки',
        'department': '#ops',
        'position': 0,
      });
      await tester.tap(find.byTooltip('Добавить ресурс'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Помощь',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Ссылка'),
        'https://example.invalid/help',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Тип ресурса'),
        'Регламент',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Теги через запятую'),
        'онбординг,  чат',
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.last.path, '/api/resources/items');
      expect(api.posts.last.body, {
        'folderId': 'f1',
        'expectedFolderRevision': 7,
        'title': 'Помощь',
        'description': '',
        'tags': ['онбординг', 'чат'],
        'type': 'Регламент',
        'position': 0,
        'url': 'https://example.invalid/help',
      });
    },
  );

  testWidgets(
    'a legacy files-only catalog stays readable without publication controls',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('moderator');
      addTearDown(chat.dispose);
      api.onGet = (_, _) => {
        'files': [
          {'id': 'flat', 'name': 'Архив.pdf', 'size': 20},
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Архив.pdf'), findsOneWidget);
      expect(find.byTooltip('Новая папка'), findsNothing);
      expect(find.byTooltip('Удалить документ'), findsNothing);
      expect(api.posts, isEmpty);
    },
  );
}
