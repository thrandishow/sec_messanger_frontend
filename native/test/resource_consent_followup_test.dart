import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/resource_data.dart';

import 'resource_concurrency_test.dart' show editRow, folder, item, showCatalog;
import 'resource_open_safety_test.dart' show observePlatform;

const oldUrl = 'https://example.invalid/old',
    newUrl = 'https://example.invalid/manual';

Future<void> tapText(WidgetTester t, String text) async {
  await t.tap(find.text(text));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('replacing a stored binary needs explicit consent to its loss', (
    t,
  ) async {
    final (:api, chat: _) = await showCatalog(
      t,
      () => {
        'folders': [folder('a', 'Folder', 5, department: '#ops')],
        'items': [
          item(7, file: {'id': 'stored', 'name': 'original.pdf', 'size': 4}),
        ],
      },
    );
    await tapText(t, 'Folder');
    await editRow(t, 'Инструкция');
    await t.tap(find.widgetWithText(ChoiceChip, 'Ссылка'));
    await t.pumpAndSettle();
    await t.enterText(find.widgetWithText(TextFormField, 'Ссылка'), newUrl);
    await tapText(t, 'Сохранить');
    expect(api.posts, isEmpty);
    expect(api.uploads, isEmpty);
    for (final part in [
      'original.pdf',
      'будет удалён',
      newUrl,
      'Папка: Folder',
      'ID папки: a',
      'Операции (#ops)',
    ]) {
      expect(
        find.descendant(
          of: find.byType(AlertDialog).last,
          matching: find.textContaining(part),
        ),
        findsOneWidget,
      );
    }
    await tapText(t, 'Не менять');
    expect(api.posts, isEmpty);
    expect(api.uploads, isEmpty);
    await tapText(t, 'Сохранить');
    expect(api.posts, isEmpty);
    await tapText(t, 'Подтвердить');
    expect(api.posts.single.path, '/api/resources/items/doc');
    expect(api.posts.single.body, {
      'expectedRevision': 7,
      'folderId': 'a',
      'expectedFolderRevision': 5,
      'position': 0,
      'title': 'Инструкция',
      'description': '',
      'tags': [],
      'type': 'Файл',
      'url': newUrl,
    });
    expect(api.uploads, isEmpty);
  });

  for (final outcome in [
    'copy',
    'open',
    'rename only',
    'move',
    'cancel',
    'directory denied',
    'channel missing',
  ]) {
    testWidgets('missed audience rename: $outcome', (t) async {
      var changed = false;
      final moved = outcome == 'move';
      Json catalog() => {
        'folders': [
          folder(
            'a',
            'Folder',
            5,
            department: changed && moved ? '#next' : '#ops',
          ),
        ],
        'items': [
          item(
            changed && outcome != 'rename only' ? 8 : 7,
            url: changed && outcome != 'rename only' ? newUrl : oldUrl,
          ),
        ],
      };
      final (:api, chat: _) = await showCatalog(t, catalog);
      final (:copied, :launched) = observePlatform(t);
      await tapText(t, 'Folder');
      await tapText(t, 'Инструкция');
      changed = true;
      final channel = moved ? '#next' : '#ops';
      api.directory['departments'] = [
        {'channel': moved ? '#ops' : '#other', 'name': 'Операции'},
        {'channel': channel, 'name': 'Logistics'},
      ];
      await tapText(t, 'Открыть в браузере');
      expect(copied, isEmpty);
      expect(launched, isEmpty);
      expect(find.text('Материал изменился'), findsOneWidget);
      final scopes = t.widgetList<Text>(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('Кому доступно:'),
        ),
      );
      expect(scopes.map((w) => w.data), [
        'Папка: Folder (a)\nКому доступно: Операции (#ops)',
        'Папка: Folder (a)\nКому доступно: Logistics ($channel)',
      ]);
      final url = outcome == 'rename only' ? oldUrl : newUrl;
      expect(
        find.text(url),
        outcome == 'rename only' ? findsNWidgets(2) : findsOneWidget,
      );
      final getsBefore = api.gets.length;
      if (outcome == 'directory denied') {
        api.onGet = (path, _) => path == '/api/resources'
            ? catalog()
            : throw const ClientError('Нет доступа.', 403);
      } else if (outcome == 'channel missing') {
        api.directory['departments'] = [
          {'channel': '#other', 'name': 'Logistics'},
        ];
      }
      await tapText(t, switch (outcome) {
        'cancel' => 'Отмена',
        'open' => 'Открыть в браузере',
        _ => 'Копировать',
      });
      expect(
        api.gets.skip(getsBefore),
        outcome == 'cancel' ? isEmpty : ['/api/resources', '/api/directory'],
      );
      expect(
        copied,
        ['copy', 'rename only', 'move'].contains(outcome) ? [url] : isEmpty,
      );
      expect(launched, outcome == 'open' ? [url] : isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
    });
  }

  testWidgets(
    'a Unicode link round-trips from editor through catalog to clipboard',
    (t) async {
      final raw = 'https://example.invalid/${List.filled(350, 'я').join()}';
      expect(raw.length, 374);
      expect(Uri.parse(raw).toString().length, 2124);
      String? saved;
      final (:api, chat: _) = await showCatalog(
        t,
        () => {
          'folders': [folder('a', 'Folder', 5)],
          'items': [if (saved != null) item(1, url: saved)],
        },
      );
      api.onPost = (_, body) {
        saved = body['url'] as String?;
        return {};
      };
      final (:copied, :launched) = observePlatform(t);
      await t.tap(find.byTooltip('Добавить ресурс'));
      await t.pumpAndSettle();
      await t.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Инструкция',
      );
      await t.enterText(find.widgetWithText(TextFormField, 'Ссылка'), raw);
      await tapText(t, 'Сохранить');
      expect(api.posts.map((p) => p.path), ['/api/resources/items']);
      expect(saved, raw);
      await tapText(t, 'Folder');
      await tapText(t, 'Инструкция');
      expect(find.text(raw), findsOneWidget);
      await tapText(t, 'Копировать');
      expect(copied, [raw]);
      expect(launched, isEmpty);
      await tapText(t, 'Инструкция');
      await tapText(t, 'Открыть в браузере');
      expect(launched, [Uri.parse(raw).toString()]);
    },
  );

  test(
    'URL limit is raw UTF-16; unsafe authorities and schemes remain invalid',
    () {
      const prefix = 'https://example.invalid/';
      final limit =
          '$prefix${List.filled((2048 - prefix.length) ~/ 2, '🙂').join()}';
      expect(limit.length, 2048);
      expect(resourceLink(limit), isNotNull);
      for (final bad in [
        '${limit}a',
        'https://login@example.invalid/a',
        'https://ex%61mple.invalid/a',
        'https://example.invalid/a b',
        'https://example.invalid/\u0001',
        r'https://example.invalid\other',
        'file:///test',
        'https:///missing-host',
      ]) {
        expect(
          resourceLink(bad),
          isNull,
          reason: bad == '${limit}a' ? '2049 UTF-16 code units' : bad,
        );
      }
    },
  );
}
