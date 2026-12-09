import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/resources.dart';

import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'tag buttons narrow the list and matched folders can still collapse',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      api.onGet = (_, _) => {
        'folders': [
          {'id': 'one', 'department': null, 'name': 'Общие', 'position': 0},
        ],
        'items': [
          for (final n in ['А', 'Б'])
            {
              'id': n,
              'folderId': 'one',
              'title': 'Материал $n',
              'description': '',
              'type': 'Ссылка',
              'tags': [n],
              'url': 'https://example.invalid',
              'position': 0,
            },
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Общие'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('#А'));
      await tester.pumpAndSettle();
      expect(find.text('Материал Б'), findsNothing);
      expect(find.text('Материал А'), findsOneWidget);
      await tester.tap(find.text('Общие'));
      await tester.pumpAndSettle();
      expect(find.text('Материал А'), findsNothing);
      await tester.tap(find.text('Общие'));
      await tester.pumpAndSettle();
      expect(find.text('Материал А'), findsOneWidget);
      await tester.tap(find.byTooltip('Фильтры'));
      await tester.pumpAndSettle();
      api.onUnauthorized!();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets(
    'a moderator can start a material from the library and choose a destination',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('moderator');
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      api.onGet = (_, _) => {
        'folders': [
          {
            'id': 'one',
            'department': null,
            'revision': 1,
            'name': 'Общие',
            'position': 0,
          },
        ],
        'items': [],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Добавить материал'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Ресурс',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Ссылка'),
        'https://example.invalid',
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Общие ·').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Теги через запятую'),
        'Тег, тег',
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.single.body['tags'], ['Тег']);
      expect(api.posts.single.body['folderId'], 'one');
    },
  );

  for (final width in [390.0, 800.0, 1280.0]) {
    testWidgets('combine and clear exact resource filters at $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      final common = {
        'type': 'Памятка',
        'tags': ['Старт'],
        'url': 'https://example.invalid',
        'description': '',
        'position': 0,
        'folderId': 'a',
      };
      api.onGet = (_, _) => {
        'folders': [
          {'id': 'b', 'name': 'Общие', 'department': null, 'position': 9},
          {'id': 'a', 'name': 'Отдел', 'department': '#ops', 'position': 1},
        ],
        'items': [
          {...common, 'id': '1', 'title': 'Азбука', 'created_at': 10},
          {
            ...common,
            'id': '2',
            'title': 'Язык',
            'created_at': 20,
            'tags': ['старт'],
          },
          {
            ...common,
            'id': '3',
            'title': 'Бланк',
            'created_at': 30,
            'type': 'Шаблон',
          },
          {
            ...common,
            'id': '4',
            'title': 'Резерв',
            'created_at': 40,
            'tags': ['Стартовый'],
          },
          {
            ...common,
            'id': '5',
            'title': 'Общий материал',
            'folderId': 'b',
            'created_at': 50,
          },
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Фильтры'));
      await tester.pumpAndSettle();
      Future<void> choose(String field, String choice) async {
        await tester.tap(find.text(field));
        await tester.pumpAndSettle();
        await tester.tap(find.text(choice).last);
        await tester.pumpAndSettle();
      }

      await choose('Все доступные', 'Операции');
      await choose('Все типы', 'Памятка');
      await choose('Все теги', 'Старт');
      await tester.tap(find.text('Применить'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Сортировка'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, 'Сначала новые'),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('Язык')).dy,
        lessThan(tester.getTopLeft(find.text('Азбука')).dy),
      );
      expect(find.text('Общие'), findsNothing);
      expect(find.text('Бланк'), findsNothing);
      expect(find.text('Резерв'), findsNothing);
      await tester.tap(find.byTooltip('Сбросить фильтры'));
      await tester.pumpAndSettle();
      expect(find.text('Общие'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Отдел')).dy,
        lessThan(tester.getTopLeft(find.text('Общие')).dy),
      );
      expect(tester.takeException(), isNull);
    });
  }
}
