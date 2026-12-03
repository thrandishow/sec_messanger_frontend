import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/organization.dart';

import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'a conflicting membership update reloads the roster before another edit',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      var reads = 0;
      api.onGet = (_, _) => {
        'users': [
          {
            'id': 'u2',
            'nickname': 'bob',
            'role': 'member',
            'active': 1,
            'departments': ++reads == 1 ? ['#ops'] : [],
          },
        ],
        'departments': [
          {'channel': '#ops', 'name': 'Операции'},
        ],
      };
      api.onPost = (_, _) =>
          throw const ClientError('Состав изменился.', 409, 'STALE_MEMBERSHIP');
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(api.posts.length, 1);
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, 'Операции'),
            )
            .value,
        isFalse,
      );
    },
  );

  testWidgets(
    'admin edits complete membership from both sides with encoded dept address',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      api.onGet = (path, _) => path == '/api/directory'
          ? api.directory
          : {
              'users': [
                {
                  'id': 'u1',
                  'nickname': 'alice',
                  'role': 'admin',
                  'active': 1,
                  'departments': ['#ops'],
                },
                {
                  'id': 'u2',
                  'nickname': 'bob',
                  'role': 'member',
                  'active': 1,
                  'departments': ['#tech'],
                },
              ],
              'departments': [
                {'channel': '#ops', 'name': 'Операции'},
                {'channel': '#tech', 'name': 'Технологии'},
              ],
            };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Операции'));
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.first.path, '/api/admin/users/u2');
      expect(api.posts.first.body, {
        'role': 'member',
        'departments': unorderedEquals(['#tech', '#ops']),
        'expectedDepartments': ['#tech'],
        'active': true,
      });
      await tester.tap(find.text('Отделы').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Операции').last);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, 'alice'),
            )
            .value,
        isTrue,
      );
      await tester.tap(find.widgetWithText(CheckboxListTile, 'bob'));
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.last.path, '/api/admin/departments/%23ops');
      expect(
        api.server.replace(path: api.posts.last.path).pathSegments.last,
        '#ops',
      );
      expect(api.posts.last.body, {
        'name': 'Операции',
        'members': unorderedEquals(['u1', 'u2']),
        'expectedMembers': ['u1'],
      });
    },
  );
}
