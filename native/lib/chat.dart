import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'workspace.dart';

part 'chat_activity.dart';
part 'chat_membership.dart';

const _notSent =
    'Сообщение не отправлено. Проверьте подключение и доступ к чату.';

typedef ChatDocument = (String, Uint8List);
typedef _ThreadCutoffs = ({int lastSeen, int sendAfter});

class Thread {
  final String target;
  final _ThreadCutoffs? _prior;
  // Once reopened, an own echo is evidence of sending, not of seeing the
  // peer's intervening messages. Keep the unread cutoff independent of it.
  late int _lastSeen = _prior?.lastSeen ?? 0;
  String title;
  final Map<int, Json> _messages = {};
  final Set<String> members = {};
  final Map<int, MessageActivity> activity = {};
  final Map<int, Future<void>> _activityRequest = {};
  final Map<int, int> activityRevision = {};
  final Set<int> _confirmedReads = {}, _reading = {}, _reacting = {};
  final Set<int> _detailIds = {};
  int _historyRequest = 0, _olderRequest = 0;
  int? _headAnchor;
  ({int before, int newest, int anchor})? _gap;
  Timer? _historyWake;
  bool _headAgain = false, _needsHead = false;
  bool _loadingOlder = false, _loadingHead = false;
  String draft = '', topic = '';
  int unread = 0;
  bool joined = false;
  bool get loading => _loadingHead || _loadingOlder;
  int? before;
  Thread(this.target, this.title) : _prior = null;
  Thread._restore(this.target, this.title, this._prior);
  int get _latestKnownId =>
      max(_prior?.sendAfter ?? 0, latest?['id'] as int? ?? 0);
  _ThreadCutoffs get _cutoffs =>
      (lastSeen: _lastSeen, sendAfter: _latestKnownId);
  bool get group => target.startsWith('#');
  List<Json> get messages =>
      _messages.values.toList()
        ..sort((a, b) => (a['id'] as int).compareTo(b['id'] as int));
  Json? latest;
  bool merge(Json m, {bool own = false}) {
    final id = m['id'] as int;
    if (_messages.containsKey(id)) return false;
    _messages[id] = m;
    if (_prior == null || !own) _lastSeen = max(_lastSeen, id);
    if (latest == null || id > (latest!['id'] as int)) latest = m;
    return true;
  }
}

class Chat extends ChangeNotifier {
  final ChatApi api;
  Json user;
  final void Function() expired;
  final Map<String, Thread> threads = {};
  List<String> people = [];
  String? active;
  String status = 'Подключение…';
  String? notice;
  bool connected = false;
  bool _closed = false;
  bool _revoked = false, foreground = true;
  int _view = 0, _activitySequence = 0;
  Timer? _activityRetry, _activityFlush;
  final _dirtyActivity = <int>{};
  final _retryIds = <int>{};
  bool _rateLimited = false;
  Set<int> _visible = {}, _readable = {};
  Thread? _uploadingTo;
  int _generation = 0, _attempts = 0;
  int _directoryRequest = 0, directoryRevision = 0, catalogRevision = 0;
  late Future<void> _latestDirectory;
  Map<String, Room> rooms = {};
  Map<String, String> departments = {};
  WebSocket? _socket;
  Timer? _retry, _deadline, _directoryRetry;
  ({Thread thread, String text, String? attachment})? _pending;
  final Set<String> _subscribed = {};
  (String, String)? _membership;
  Timer? _pace, _ackTimeout;
  final _backoff = <(String, String), Timer>{};
  final _delays = <(String, String), int>{};
  bool _catalogReady = false;
  int? _sentAfter; // Latest stored ID in the target when the frame went out.
  bool get _sent => _sentAfter != null;
  // Late own echoes fence later sends, but do not suppress an unseen incoming DM.
  final _closedAt = <String, _ThreadCutoffs>{};
  Chat(this.api, this.user, this.expired) {
    api.onUnauthorized = _expire;
  }
  String get nickname => user['nickname'] as String;
  bool get uploading => _uploadingTo != null;
  bool get busy => _pending != null || uploading;
  bool get sessionActive => !_closed && !_revoked;
  bool get admin => sessionActive && user['role'] == 'admin';
  bool get moderator => sessionActive && (admin || user['role'] == 'moderator');
  bool canWrite(Thread t) =>
      sessionActive &&
      identical(threads[t.target], t) &&
      (!t.group || rooms[t.target]?.canWrite == true);
  bool canSend(Thread t) =>
      connected &&
      !busy &&
      (!t.group || _catalogReady && t.joined) &&
      canWrite(t);
  bool _valid(int gen) => !_closed && !_revoked && _generation == gen;
  void _expire() {
    if (_closed || _revoked) return;
    _revoked = true;
    _retry?.cancel();
    _reset();
    active = null;
    threads.clear();
    rooms.clear();
    departments.clear();
    people.clear();
    changed();
    expired();
  }

  void changed() {
    if (!_closed) notifyListeners();
  }

  void complain(Object e) {
    if (e is ClientError && e.status == 401) {
      _expire();
      return;
    }
    notice = errorMessage(e);
    changed();
  }

  void consumeNotice() {
    notice = null;
  }

  Future<void> start() async {
    if (_closed || _revoked) return;
    final gen = ++_generation;
    _retry?.cancel();
    _reset();
    unawaited(_socket?.close());
    _socket = null;
    status = 'Подключение…';
    changed();
    try {
      final ws = await api.connect();
      if (!_valid(gen)) {
        await ws.close();
        return;
      }
      _socket = ws;
      ws.listen(
        (frame) {
          if (!_valid(gen) || !identical(ws, _socket)) return;
          try {
            _event(jsonDecode(frame as String) as Json, gen);
          } catch (_) {
            unawaited(ws.close());
          }
        },
        onError: (Object _) {},
        onDone: () {
          if (_valid(gen)) unawaited(_disconnected(gen));
        },
      );
    } catch (_) {
      if (_valid(gen)) await _disconnected(gen);
    }
  }

  void _reset() {
    _changeView();
    if (busy && sessionActive) {
      notice = _sent ? codes['MESSAGE_TIMEOUT'] : _notSent;
    }
    connected = false;
    _directoryRetry?.cancel();
    _deadline?.cancel();
    _pending = null;
    _uploadingTo = null;
    _resetMembership();
    for (final t in threads.values) {
      t._historyRequest++;
      t._olderRequest++;
      t._loadingHead = t._loadingOlder = t._headAgain = false;
      if (!sessionActive) t._historyWake?.cancel();
      t.joined = false;
      t.members.clear();
    }
  }

  Future<void> _disconnected(int gen) async {
    _reset();
    status = 'Нет связи';
    changed();
    try {
      await api.get('/api/auth/me');
      final presence = await api.get('/api/chat/status');
      if (!_valid(gen)) return;
      if (presence['connected'] == true) {
        status = 'Аккаунт открыт на другом устройстве';
        changed();
        return;
      }
    } on ClientError catch (e) {
      if (e.status == 401 && _valid(gen)) {
        _expire();
        return;
      }
    } catch (_) {}
    if (!_valid(gen)) return;
    _attempts = (_attempts + 1).clamp(1, 5);
    _retry = Timer(Duration(seconds: 1 << (_attempts - 1)), start);
  }

  Future<void> refreshDirectory() =>
      _latestDirectory = _applyDirectory(++_directoryRequest, _generation);
  Future<void> _applyDirectory(int request, int gen) async {
    final d = Directory.fromJson(await api.get('/api/directory'));
    if (!_valid(gen)) return;
    if (request != _directoryRequest) return _latestDirectory;
    rooms = d.rooms;
    _directoryRetry?.cancel();
    _catalogReady = true;
    departments = d.departments;
    for (final t
        in threads.values
            .where((t) => t.group && !rooms.containsKey(t.target))
            .toList()) {
      t._historyWake?.cancel();
      threads.remove(t.target);
    }
    if (active != null && !threads.containsKey(active)) {
      active = null;
      _changeView();
    }
    for (final room in rooms.values) {
      if (!_closedAt.containsKey(room.channel)) {
        (threads[room.channel] ??= Thread(room.channel, room.name)).title =
            room.name;
      }
    }
    for (final key in d.conversations) {
      if (_closedAt.containsKey(key)) continue;
      threads.putIfAbsent(key, () => Thread(key, key));
    }
    people = d.people.where((n) => n != nickname).toList()..sort();
    directoryRevision = request;
    catalogRevision++;
    _scheduleBroker();
    changed();
  }

  Future<String> createRoom(
    String channel,
    String name,
    String kind,
    String? department,
  ) async {
    if (!moderator ||
        department != null && !departments.containsKey(department)) {
      throw const ClientError('Недостаточно прав для этого отдела.');
    }
    if (!roomAddress.hasMatch(channel) ||
        name.trim().isEmpty ||
        name.trim().length > 80 ||
        !{'channel', 'chat'}.contains(kind)) {
      throw const ClientError('Проверьте название и адрес комнаты.');
    }
    await api.post('/api/rooms', {
      'channel': channel,
      'name': name.trim(),
      'kind': kind,
      'department': department,
    });
    return channel;
  }

  Future<bool> discoverCreatedRoom(String channel) async {
    final gen = _generation;
    for (var attempt = 0; attempt < 5 && _valid(gen); attempt++) {
      try {
        await refreshDirectory();
        if (!_valid(gen)) return false;
        if (rooms.containsKey(channel)) return true;
      } catch (e) {
        if (!_valid(gen)) return false;
        if (attempt == 4 || e is ClientError && (e.status ?? 500) < 500) {
          rethrow;
        }
      }
      if (attempt < 4) {
        await Future<void>.delayed(Duration(milliseconds: 500 << attempt));
      }
    }
    return false;
  }

  Future<void> _ready(int gen, [int attempt = 0]) async {
    final dm = threads[active];
    if (attempt == 0) {
      _resumeHistory(dm);
      if (foreground && dm != null && !dm.group) unawaited(_refreshStream(dm));
    }
    try {
      await refreshDirectory();
      if (!_valid(gen) || !connected) return;
      final activeRoom = threads[active];
      _resumeHistory(activeRoom);
      if (activeRoom != null && activeRoom.group && foreground) {
        await _refreshStream(activeRoom);
      }
    } catch (e) {
      if (!_valid(gen) || !connected) return;
      final status = e is ClientError ? e.status : null;
      final transient = status == null || status == 429 || status >= 500;
      if (!_catalogReady && transient) {
        _directoryRetry?.cancel();
        _directoryRetry = Timer(
          Duration(seconds: status == 429 ? 60 : 1 << attempt),
          () {
            if (_valid(gen) && connected && !_catalogReady) {
              unawaited(_ready(gen, (attempt + 1).clamp(0, 5)));
            }
          },
        );
      }
      if (attempt == 0 || !transient) complain(e);
    }
  }

  void _event(Json e, int gen) {
    final channel = e['channel'] as String?;
    final t = threads[channel];
    switch (e['type']) {
      case 'ready':
        if (e['nickname'] != nickname) {
          _expire();
          return;
        }
        connected = true;
        status = 'В сети';
        _attempts = 0;
        unawaited(_ready(gen));
      case 'directory_changed':
        unawaited(resynchronize(historyToo: false));
      case 'resources_changed':
        catalogRevision++;
      case 'resync':
        unawaited(resynchronize());
      case 'activity_changed':
        final room = threads[active];
        if (room != null && foreground) {
          _invalidateActivity(room, (e['ids'] as List).whereType<int>());
        }
      case 'join':
        if (e['nickname'] == nickname) {
          _joined(channel!);
        }
        t?.members.add(e['nickname']);
      case 'part':
        t?.members.remove(e['nickname']);
        if (e['nickname'] == nickname) _parted(channel!);
      case 'names':
        if ((e['members'] as List).any((m) => m['nickname'] == nickname)) {
          _joined(channel!);
        }
        t?.members
          ?..clear()
          ..addAll((e['members'] as List).map((v) => v['nickname'] as String));
      case 'topic':
        t?.topic = e['text'] as String;
      case 'quit':
        for (final room in threads.values) {
          room.members.remove(e['nickname']);
        }
      case 'message':
        final dest = e['target'] as String, from = e['from'] as String;
        final peer = dest.startsWith('#') || from == nickname ? dest : from;
        final message = _pending, after = _sentAfter;
        final ack =
            after != null &&
            message != null &&
            from == nickname &&
            message.thread.target == dest &&
            (e['id'] as int) > after &&
            message.text == e['text'] &&
            message.attachment == e['attachment']?['id'];
        if (ack) {
          if (identical(threads[peer], message.thread) &&
              message.attachment == null &&
              message.thread.draft == message.text) {
            message.thread.draft = '';
          }
          _deadline?.cancel();
          _sentAfter = null;
          _pending = null;
          _scheduleBroker();
        }
        final closedAt = _closedAt[peer];
        final id = e['id'] as int;
        if (closedAt != null && from == nickname && id > closedAt.sendAfter) {
          _closedAt[peer] = (lastSeen: closedAt.lastSeen, sendAfter: id);
        }
        if (peer.startsWith('#') &&
                (!rooms.containsKey(peer) || !threads.containsKey(peer)) ||
            closedAt != null && (from == nickname || id <= closedAt.lastSeen)) {
          if (ack) changed();
          return;
        }
        _closedAt.remove(peer);
        final room = threads.putIfAbsent(
          peer,
          () => Thread._restore(peer, rooms[peer]?.name ?? peer, closedAt),
        );
        if (room.merge(e, own: from == nickname) &&
            peer != active &&
            from != nickname) {
          room.unread++;
        }
      case 'error':
        _brokerError(e['code']);
        notice = codes[e['code']] ?? 'Сервер отклонил команду (${e['code']}).';
    }
    changed();
  }

  bool _command(Json command) {
    final socket = _socket;
    if (socket != null && socket.readyState == WebSocket.open) {
      try {
        socket.add(jsonEncode(command));
        return true;
      } catch (_) {
        // The socket did not accept this command. Do not start its ACK clock.
      }
    }
    _retireSocket();
    return false;
  }

  void _retireSocket() {
    final socket = _socket;
    _socket = null;
    _reset(); // Fence the untagged lane before allowing another command.
    unawaited(socket?.close());
    changed();
  }

  void open(String target) {
    if (!sessionActive ||
        (target.startsWith('#')
            ? !rooms.containsKey(target)
            : !peerNickname.hasMatch(target) || target == nickname)) {
      return;
    }
    final closedAt = _closedAt.remove(target);
    final t = threads.putIfAbsent(
      target,
      () => Thread._restore(target, rooms[target]?.name ?? target, closedAt),
    );
    _changeView();
    t.activity.clear();
    active = target;
    t.unread = 0;
    t.joined = _subscribed.contains(target);
    _scheduleBroker();
    unawaited(history(t));
    changed();
  }

  void back() {
    _changeView();
    active = null;
    changed();
  }

  void leave(Thread t) {
    _changeView();
    t._historyWake?.cancel();
    _closedAt[t.target] = t._cutoffs;
    threads.remove(t.target);
    _scheduleBroker();
    active = null;
    changed();
  }

  Future<void> history(
    Thread t, {
    bool older = false,
    bool force = false,
  }) async {
    if (!sessionActive || !identical(threads[t.target], t)) return;
    if (older && (t._loadingOlder || t.before == null)) return;
    if (!older && (t._loadingHead || t._historyWake?.isActive == true)) {
      if (force && t._loadingHead) t._headAgain = true;
      return;
    }
    final gen = _generation,
        request = older ? ++t._olderRequest : ++t._historyRequest;
    bool current() =>
        _valid(gen) &&
        identical(threads[t.target], t) &&
        request == (older ? t._olderRequest : t._historyRequest);
    if (older) {
      t._loadingOlder = true;
    } else {
      // Remember interrupted head requests even before their first page.
      t._needsHead = true;
      t._loadingHead = true;
    }
    changed();
    // A background DM can receive live rows before its first history request.
    // Bridge to the oldest such row, not to the newest frame or this page.
    final liveFloor =
        !older &&
            t._headAnchor == null &&
            t._gap == null &&
            t._messages.isNotEmpty
        ? t._messages.keys.reduce(min)
        : null;
    var resumed = t._gap != null;
    try {
      // Share the HTTP budget with the rest of the app. Checkpoint every
      // successful page before yielding, not just the end of the entire gap.
      for (var pages = 0; pages < 8 && current(); pages++) {
        final before = older ? t.before : t._gap?.before;
        final page = await api.get('/api/history', {
          'target': t.target,
          if (before != null) 'before': '$before',
        });
        if (!current()) return;
        final messages = rows(page, 'messages'),
            next = page['nextBefore'] as int?;
        if (before != null && next != null && next >= before) {
          throw const ClientError('Не удалось продолжить загрузку истории.');
        }
        for (final message in messages) {
          t.merge(message, own: message['from'] == nickname);
        }
        if (older) {
          t.before = next;
          return;
        }
        final committed = t._headAnchor;
        final anchor = t._gap?.anchor ?? committed ?? liveFloor;
        final newest =
            t._gap?.newest ?? (messages.lastOrNull?['id'] as int? ?? 0);
        if (anchor != null && next != null && next > anchor) {
          t._gap = (before: next, newest: newest, anchor: anchor);
          continue;
        }
        t._gap = null;
        if (committed == null) t.before = next;
        if (committed == null || newest > committed) t._headAnchor = newest;
        // A reconnect or hint may have arrived after the saved head snapshot.
        if (!resumed && !t._headAgain) {
          t._needsHead = false;
          return;
        }
        resumed = t._headAgain = false;
      }
      if (current()) _wakeHistory(t, const Duration(seconds: 5));
    } catch (e) {
      if (current()) {
        final status = e is ClientError ? e.status : null;
        if (!older &&
            (e is IOException ||
                e is TimeoutException ||
                status == 429 ||
                (status ?? 0) >= 500)) {
          _wakeHistory(t, Duration(seconds: status == 429 ? 60 : 5));
        } else if (!older) {
          t._needsHead = false;
        }
        complain(e);
      }
    } finally {
      if (request == (older ? t._olderRequest : t._historyRequest)) {
        if (older) {
          t._loadingOlder = false;
        } else {
          t._loadingHead = false;
        }
        changed();
      }
    }
  }

  void _wakeHistory(Thread t, Duration delay) {
    if (t._historyWake?.isActive == true) return;
    t._historyWake = Timer(delay, () {
      if (connected && foreground && (!t.group || _catalogReady)) {
        unawaited(history(t));
      }
    });
  }

  void _resumeHistory(Thread? selected) {
    if (!foreground || !connected) return;
    for (final t in threads.values) {
      if (t != selected &&
          t._needsHead &&
          !t._loadingHead &&
          (!t.group || _catalogReady)) {
        _wakeHistory(t, const Duration(seconds: 5));
      }
    }
  }

  void send(Thread t, String text, {String? attachment}) {
    if (!canSend(t)) return;
    if (text.trim().isEmpty ||
        utf8.encode(text).length > 350 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) {
      complain(const ClientError('Введите одну строку до 350 байт.'));
      return;
    }
    _queueMessage(t, text, attachment);
  }

  void _queueMessage(Thread t, String text, String? attachment) {
    _pending = (thread: t, text: text, attachment: attachment);
    _deadline = Timer(const Duration(seconds: 15), () {
      _pending = null;
      notice = _notSent;
      _scheduleBroker();
      changed();
    });
    _pumpBroker();
    changed();
  }

  Future<void> attach(Thread t, String name, Uint8List data) =>
      pickAndAttach(t, () => (name, data));

  Future<void> pickAndAttach(
    Thread t,
    FutureOr<ChatDocument?> Function() pick,
  ) async {
    if (!canSend(t)) return;
    final gen = _generation;
    _uploadingTo = t;
    bool current() => _valid(gen) && identical(_uploadingTo, t);
    changed();
    try {
      // Pin the original thread before the native picker or upload can yield.
      final selection = pick();
      final document = selection is ChatDocument ? selection : await selection;
      if (!current() || document == null) return;
      if (!connected || !canWrite(t)) {
        notice = _notSent;
        return;
      }
      final file = await api.upload(
        'chat',
        document.$1,
        document.$2,
        target: t.target,
      );
      if (!current()) return;
      if (connected && canWrite(t)) {
        _queueMessage(t, 'Документ', file['id'] as String);
      } else {
        notice = _notSent;
      }
    } catch (e) {
      if (current()) complain(e);
    } finally {
      if (current()) {
        _uploadingTo = null;
        _scheduleBroker();
        changed();
      }
    }
  }

  @override
  void dispose() {
    _closed = true;
    for (final t in threads.values) {
      t._historyWake?.cancel();
    }
    _directoryRetry?.cancel();
    _activityRetry?.cancel();
    _activityFlush?.cancel();
    _resetMembership();
    api.onUnauthorized = null;
    _generation++;
    _retry?.cancel();
    _deadline?.cancel();
    unawaited(_socket?.close());
    api.close();
    super.dispose();
  }
}
