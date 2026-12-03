import 'package:flutter_test/flutter_test.dart';

import 'workspace_fixture.dart';

void main() {
  test(
    'the directory, not the role or channel slug, grants publishing',
    () async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.connected = true;
      final news = chat.threads['#news']!..joined = true;
      expect(chat.canSend(news), isFalse);
      chat.user['role'] = 'member';
      (api.directory['channels'] as List)[1]['canWrite'] = true;
      await chat.refreshDirectory();
      expect(
        chat.canSend(news),
        isTrue,
        reason: 'creator may publish after demotion',
      );
      api.directory['channels'] = [];
      await chat.refreshDirectory();
      chat.open('#news');
      expect(
        chat.active,
        isNull,
        reason: 'a stale picker must not reopen a revoked room',
      );
      expect(chat.canSend(news), isFalse);
      expect(api.gets, isNot(contains('/api/history')));
    },
  );
}
