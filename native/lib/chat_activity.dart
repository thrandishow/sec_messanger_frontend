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
    threads[active]?._activityRequest.clear();
    _activityRetry?.cancel();
    _activityFlush?.cancel();
    _dirtyActivity.clear();
    _retryIds.clear();
    _rateLimited = false;
    _visible = {};
    _readable = {};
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
    if (!_catalogReady && _directoryRetry?.isActive == true) {
      // The scheduled request will read the current directory. DMs do not
      // depend on room discovery and have their own history checkpoint.
      final t = threads[active];
      if (historyToo) _resumeHistory(t);
      if (historyToo && connected && foreground && t != null && !t.group) {
        await _refreshStream(t);
      }
      return;
    }
    try {
      await refreshDirectory();
      if (!_valid(gen)) return;
      final t = threads[active];
      if (historyToo) _resumeHistory(t);
      if (t == null || !foreground) return;
      if (t.group) _scheduleBroker();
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
    // Events may have been missed for any row, including the latest page.
    // Only successful authorized replies may repopulate the summary cache.
    t.activity.clear();
    // A resync can invalidate a snapshot already being fetched for the view.
    _invalidateActivity(t, ids.where(t._activityRequest.containsKey));
    await refreshActivity(t, ids);
    if (_at(t, view)) await _markVisible(t, _readable, view);
  }

  Iterable<List<int>> _batches(Iterable<int> ids) sync* {
    final all = ids.toSet().toList();
    for (var i = 0; i < all.length; i += 100) {
      yield all.sublist(i, (i + 100).clamp(0, all.length));
    }
  }

  void _retryActivity(Thread t, Iterable<int> ids, Object error, int view) {
    if (!_at(t, view)) return;
    final status = error is ClientError ? error.status : null;
    if (status != null && status != 429 && status < 500) return;
    // Keep the cooldown even if the row is offscreen. Only watched IDs
    // actually make a request when the timer fires.
    _retryIds.addAll(ids);
    if (_retryIds.isEmpty) return;
    final slow = status == 429;
    if (_activityRetry?.isActive == true && (!slow || _rateLimited)) return;
    _activityRetry?.cancel();
    _rateLimited = slow;
    _activityRetry = Timer(Duration(seconds: slow ? 60 : 5), () async {
      _rateLimited = false;
      if (!_at(t, view)) return;
      final ids = _retryIds
          .where((id) => _visible.contains(id) || t._detailIds.contains(id))
          .toList();
      _retryIds.clear();
      if (ids.isEmpty) return;
      await refreshActivity(t, ids);
      if (_at(t, view) && _activityRetry?.isActive != true) {
        await _markVisible(t, _readable, view);
      }
    });
  }

  // Both the local commit and the socket may invalidate the same summary.
  void _invalidateActivity(Thread t, Iterable<int> ids) {
    final view = _view;
    if (!_at(t, view)) return;
    _dirtyActivity.addAll(ids.where(t._messages.containsKey));
    bool ready(int id) =>
        !t._reading.contains(id) &&
        !t._reacting.contains(id) &&
        !t._activityRequest.containsKey(id);
    if (_activityFlush?.isActive == true || !_dirtyActivity.any(ready)) return;
    _activityFlush = Timer(const Duration(milliseconds: 60), () {
      if (!_at(t, view)) return;
      final batch = _dirtyActivity.where(ready).toSet();
      _dirtyActivity.removeAll(batch);
      // If the refresh fails, reentering the viewport must miss the cache.
      for (final id in batch) {
        t.activity.remove(id);
      }
      unawaited(refreshActivity(t, batch));
    });
  }

  Future<void> refreshActivity(Thread t, Iterable<int> ids) async {
    final view = _view;
    if (!_at(t, view)) return;
    if (_rateLimited) {
      for (final id in ids.where(t._messages.containsKey).toList()) {
        // If scrolled away before retry, refetch on entry.
        t.activity.remove(id);
        if (_visible.contains(id) || t._detailIds.contains(id)) {
          _retryIds.add(id);
        }
      }
      return;
    }
    final waiting = <Future<void>>{};
    for (final candidates in _batches(ids.where(t._messages.containsKey))) {
      if (!_at(t, view)) return;
      final batch = <int>[];
      for (final id in candidates) {
        if (_retryIds.contains(id)) continue;
        final pending = t._activityRequest[id];
        if (pending == null) {
          batch.add(id);
        } else {
          waiting.add(pending);
        }
      }
      if (batch.isEmpty) continue;
      final done = Completer<void>();
      final seq = ++_activitySequence;
      for (final id in batch) {
        t._activityRequest[id] = done.future;
      }
      try {
        final result = await api.post('/api/messages/activity', {'ids': batch});
        if (!_at(t, view)) return;
        for (final row in rows(result, 'messages')) {
          final id = row['id'] as int;
          if (t._activityRequest[id] != done.future) continue;
          t.activity[id] = MessageActivity.fromJson(row);
          t.activityRevision[id] = seq;
          if (t.activity[id]!.readByMe) t._confirmedReads.add(id);
        }
        changed();
      } catch (e) {
        if (_at(t, view)) {
          if (e is ClientError && [401, 403, 404].contains(e.status)) {
            for (final id in batch) {
              if (t._activityRequest[id] == done.future) t.activity.remove(id);
            }
          }
          _retryActivity(t, batch, e, view);
          complain(e);
        }
        return;
      } finally {
        for (final id in batch) {
          if (t._activityRequest[id] == done.future) {
            t._activityRequest.remove(id);
          }
        }
        done.complete();
        _invalidateActivity(t, const []);
      }
    }
    if (waiting.isNotEmpty) await Future.wait(waiting);
  }

  Future<void> showViewport(
    Thread t,
    Set<int> ids, {
    Set<int>? readable,
  }) async {
    if (!isCurrent(t)) return;
    final visible = foreground && connected
        ? ids.where(t._messages.containsKey).toSet()
        : <int>{};
    final ready = visible.intersection(readable ?? ids);
    if (setEquals(visible, _visible) && setEquals(ready, _readable)) return;
    _readable = ready;
    _visible = visible;
    final view = _view;
    if (!_at(t, view) || visible.isEmpty) return;
    await refreshActivity(
      t,
      visible.where((id) => !t.activity.containsKey(id)),
    );
    if (!_at(t, view)) return;
    await _markVisible(t, ready, view);
  }

  Future<void> _markVisible(Thread t, Set<int> visible, int view) async {
    for (final batch in _batches(visible)) {
      if (!_at(t, view) || _rateLimited) return;
      final unread = [
        for (final id in batch)
          if (_readable.contains(id) &&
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
        if (_at(t, view)) _invalidateActivity(t, unread);
      } catch (e) {
        if (_at(t, view)) {
          _retryActivity(t, unread, e, view);
          complain(e);
        }
      } finally {
        t._reading.removeAll(unread);
        _invalidateActivity(t, const []);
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
      if (_at(t, view)) _invalidateActivity(t, [id]);
    } catch (e) {
      if (_at(t, view)) complain(e);
    } finally {
      t._reacting.remove(id);
      _invalidateActivity(t, const []);
    }
  }
}
