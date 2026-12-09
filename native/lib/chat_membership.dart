part of 'chat.dart';

// The gateway's errors carry neither a room nor a command ID. Give messages,
// JOIN and PART one acknowledgement lane; never evict a thread to free a slot.
extension _ChatMembership on Chat {
  void _resetMembership() {
    _pace?.cancel();
    _ackTimeout?.cancel();
    _pace = null;
    _membership = null;
    for (final timer in _backoff.values) {
      timer.cancel();
    }
    _backoff.clear();
    _delays.clear();
    _subscribed.clear();
    _catalogReady = false;
    _sentAfter = null;
  }

  void _scheduleBroker() {
    if (!connected ||
        !sessionActive ||
        _socket == null ||
        _pace?.isActive == true) {
      return;
    }
    _pace = Timer(const Duration(milliseconds: 300), _pumpBroker);
  }

  void _pumpBroker() {
    if (!connected ||
        !sessionActive ||
        _socket == null ||
        _membership != null ||
        _sent) {
      return;
    }
    final message = _pending;
    if (message != null) {
      final thread = message.thread;
      if (!canWrite(thread)) {
        _pending = null;
        _deadline?.cancel();
        notice = _notSent;
        changed();
      } else if (!thread.group ||
          _catalogReady && _subscribed.contains(thread.target)) {
        final after = thread._latestKnownId;
        if (!_command({
          'type': 'message',
          'target': thread.target,
          'text': message.text,
          'attachmentId': ?message.attachment,
        })) {
          return;
        }
        _sentAfter = after;
        _deadline?.cancel();
        _deadline = Timer(const Duration(seconds: 12), () {
          _retireSocket();
          if (identical(threads[thread.target], thread)) {
            unawaited(history(thread));
          }
        });
        return;
      }
    }
    // DMs are authorized directly by the gateway. Room commands need this
    // connection's catalog; reserve the original publication target before navigation.
    if (!_catalogReady) return;
    final pinned = _pending?.thread ?? _uploadingTo;
    final wanted = <String>{
      if (pinned != null && pinned.group && canWrite(pinned)) pinned.target,
      if (rooms.containsKey(active) && threads.containsKey(active)) active!,
      for (final key in rooms.keys)
        if (threads.containsKey(key)) key,
    }.take(20).toList();
    final part = _subscribed
        .where((c) => !wanted.contains(c) && !_backoff.containsKey(('part', c)))
        .firstOrNull;
    final join = wanted
        .where(
          (c) => !_subscribed.contains(c) && !_backoff.containsKey(('join', c)),
        )
        .firstOrNull;
    if (part != null) {
      _membership = ('part', part);
    } else if (join != null && _subscribed.length < 20) {
      _membership = ('join', join);
    } else {
      return;
    }
    final (type, room) = _membership!;
    if (!_command({'type': type, 'channel': room})) return;
    _ackTimeout = Timer(const Duration(seconds: 15), () {
      if (sessionActive && _membership != null) _retireSocket();
    });
  }

  void _ack(String type, String room) {
    final key = (type, room);
    if (_membership == key) {
      _membership = null;
      _ackTimeout?.cancel();
    }
    _backoff.remove(key)?.cancel();
    _delays.remove(key);
    _scheduleBroker();
  }

  void _joined(String room) {
    final fresh = _subscribed.add(room);
    _ack('join', room);
    final t = threads[room];
    if (t == null || !rooms.containsKey(room)) return;
    t.joined = true;
    if (fresh && foreground) {
      unawaited(
        t.target == active ? _refreshStream(t) : history(t, force: true),
      );
    }
  }

  void _parted(String room) {
    _subscribed.remove(room);
    threads[room]?.joined = false;
    threads[room]?.members.clear();
    _ack('part', room);
  }

  void _brokerError(String code) {
    final key = _membership;
    if (key != null) {
      _membership = null;
      _ackTimeout?.cancel();
      if (key.$1 == 'part' && code == 'NOT_JOINED') {
        _parted(key.$2);
      } else if (key.$1 == 'part' && code == 'FORBIDDEN') {
        _retireSocket();
        return;
      } else {
        final delay = ((_delays[key] ?? 300) * 2).clamp(600, 30000);
        _delays[key] = delay;
        _backoff[key] = Timer(Duration(milliseconds: delay), () {
          _backoff.remove(key);
          _scheduleBroker();
        });
      }
    } else if (_sent) {
      if (code == 'NOT_JOINED' && _pending != null) {
        _parted(_pending!.thread.target);
      }
      _sentAfter = null;
      _pending = null;
      _deadline?.cancel();
    }
    if (code == 'FORBIDDEN') unawaited(resynchronize(historyToo: false));
    _scheduleBroker();
  }
}
