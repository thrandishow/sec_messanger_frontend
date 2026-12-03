part of 'chat.dart';

// IDs on the socket are invalidation hints, never authorization or message data.
extension ChatActivity on Chat {
  int get viewRevision => _view;
  void watchDetail(Thread t, int id, bool open) {
    if (!open) {
      t._detailIds.remove(id);
    } else if (isCurrent(t) && t._messages.containsKey(id)) {
      t._detailIds.add(id);
    }
  }

  bool isCurrent(Thread t) =>
      !_closed &&
      !_revoked &&
      active == t.target &&
      identical(threads[t.target], t);
  bool _at(Thread t, int view) =>
      isCurrent(t) && view == _view && foreground && connected;
  void _changeView() {
    _view++;
    _visible = {};
  }

  void setForeground(bool value) {
    if (_closed || _revoked || foreground == value) return;
    foreground = value;
    _changeView();
    changed();
    if (value) unawaited(connected ? resynchronize() : start());
  }

  Future<void> resynchronize({bool historyToo = true}) async {
    final gen = _generation;
    try {
      await refreshDirectory();
      if (!_valid(gen)) return;
      final t = threads[active];
      if (t == null || !foreground) return;
      if (t.group) _join(t);
      if (historyToo) await _refreshStream(t);
    } catch (e) {
      if (_valid(gen)) complain(e);
    }
  }

  Future<void> _refreshStream(Thread t) async {
    final view = _view;
    await history(t, force: true);
    if (!_at(t, view)) return;
    // Refresh the latest page and older bubbles actually on screen. Discard
    // unseen cached summaries; scrolling back will fetch their current state.
    final ids = {
      ..._visible,
      ...t._detailIds,
      ...t.messages.reversed.take(50).map((m) => m['id'] as int),
    };
    t.activity.removeWhere((id, _) => !ids.contains(id));
    await refreshActivity(t, ids);
    if (_at(t, view)) await _markVisible(t, _visible, view);
  }

  Iterable<List<int>> _batches(Iterable<int> ids) sync* {
    final all = ids.toSet().toList();
    for (var i = 0; i < all.length; i += 100) {
      yield all.sublist(i, (i + 100).clamp(0, all.length));
    }
  }

  Future<void> refreshActivity(Thread t, Iterable<int> ids) async {
    final view = _view;
    if (!_at(t, view)) return;
    for (final batch in _batches(ids.where(t._messages.containsKey))) {
      if (!_at(t, view)) return;
      final seq = ++_activitySequence;
      for (final id in batch) {
        t._activityRequest[id] = seq;
      }
      try {
        final result = await api.post('/api/messages/activity', {'ids': batch});
        if (!_at(t, view)) return;
        for (final row in rows(result, 'messages')) {
          final id = row['id'] as int;
          if (t._activityRequest[id] != seq || !batch.contains(id)) continue;
          t.activity[id] = MessageActivity.fromJson(row);
          t.activityRevision[id] = seq;
          if (t.activity[id]!.readByMe) t._confirmedReads.add(id);
        }
        changed();
      } catch (e) {
        if (_at(t, view)) complain(e);
        return;
      }
    }
  }

  Future<void> showViewport(Thread t, Set<int> ids) async {
    if (!isCurrent(t)) return;
    final visible = foreground && connected
        ? ids.where(t._messages.containsKey).toSet()
        : <int>{};
    if (setEquals(visible, _visible)) return;
    _visible = visible;
    final view = _view;
    if (!_at(t, view) || visible.isEmpty) return;
    await refreshActivity(
      t,
      visible.where((id) => !t.activity.containsKey(id)),
    );
    if (!_at(t, view)) return;
    await _markVisible(t, visible, view);
  }

  Future<void> _markVisible(Thread t, Set<int> visible, int view) async {
    for (final batch in _batches(visible)) {
      if (!_at(t, view)) return;
      final unread = [
        for (final id in batch)
          if (_visible.contains(id) &&
              t._messages[id]?['from'] != nickname &&
              t.activity[id]?.readByMe == false &&
              !t._confirmedReads.contains(id) &&
              !t._reading.contains(id))
            id,
      ];
      if (unread.isEmpty) continue;
      t._reading.addAll(unread);
      try {
        await api.post('/api/messages/read', {'ids': unread});
        t._confirmedReads.addAll(unread);
        if (_at(t, view)) await refreshActivity(t, unread);
      } catch (e) {
        if (_at(t, view)) complain(e);
      } finally {
        t._reading.removeAll(unread);
      }
    }
  }

  Future<Json> activityDetail(Thread t, int id) async {
    final view = _view;
    if (!_at(t, view) || !t._messages.containsKey(id)) {
      throw const ClientError('Сообщение недоступно.');
    }
    final result = await api.get('/api/messages/$id/activity');
    if (!_at(t, view)) throw const ClientError('Сообщение недоступно.');
    return result;
  }

  Future<void> react(Thread t, int id, String emoji, bool active) async {
    final view = _view;
    if (!_at(t, view) ||
        !t._messages.containsKey(id) ||
        !reactionPalette.contains(emoji) ||
        !t._reacting.add(id)) {
      return;
    }
    try {
      await api.post('/api/messages/$id/reaction', {
        'emoji': emoji,
        'active': active,
      });
      if (_at(t, view)) await refreshActivity(t, [id]);
    } catch (e) {
      if (_at(t, view)) complain(e);
    } finally {
      t._reacting.remove(id);
    }
  }
}
