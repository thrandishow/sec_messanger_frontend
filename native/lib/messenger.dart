import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'activity_sheet.dart';
import 'workspace.dart';
import 'chat.dart';
import 'design.dart';
import 'files.dart';
import 'organization.dart';
import 'room_picker.dart';

Future<void> showPrivacy(BuildContext context) => showDialog<void>(
  context: context,
  builder: (c) => AlertDialog(
    title: const Text('Приватность'),
    content: const SizedBox(
      width: 400,
      child: SingleChildScrollView(
        child: Text(
          'HTTPS и WSS защищают соединение с локальным сервером. Сервер обрабатывает текст сообщений.\n\nПереписка и документы хранятся на сервере вашей сети. Историю отдела видят его нынешние сотрудники и администраторы. Для личного сообщения собеседник должен быть в сети.\n\nАккаунт поддерживает одно активное подключение. Перед переходом на другое устройство выйдите из аккаунта.',
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(c),
        child: const Text('Готово'),
      ),
    ],
  ),
);

class Messenger extends StatefulWidget {
  final Chat chat;
  final Future<void> Function() logout;
  const Messenger({super.key, required this.chat, required this.logout});
  @override
  State<Messenger> createState() => _MessengerState();
}

class _MessengerState extends State<Messenger> with WidgetsBindingObserver {
  final search = TextEditingController();
  String query = '';
  String filter = 'all';
  Chat get chat => widget.chat;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final life = WidgetsBinding.instance.lifecycleState;
    if (life != null && life != AppLifecycleState.resumed) {
      chat.setForeground(false);
    }
    chat.addListener(update);
  }

  @override
  void dispose() {
    search.dispose();
    WidgetsBinding.instance.removeObserver(this);
    chat.removeListener(update);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      chat.setForeground(state == AppLifecycleState.resumed);

  void update() {
    if (!mounted) return;
    setState(() {});
    final msg = chat.notice;
    if (msg != null) {
      chat.consumeNotice();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(msg)));
        }
      });
    }
  }

  Future<void> contacts() async {
    try {
      await chat.refreshDirectory();
    } catch (e) {
      chat.complain(e);
      return;
    }
    if (!mounted) return;
    final selected = await showDialog<String>(
      context: context,
      builder: (_) => RoomPicker(chat: chat),
    );
    if (!mounted || selected == null) return;
    if (selected.isEmpty) {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => RoomEditor(chat: chat),
      );
    } else {
      chat.open(selected);
    }
  }

  void menu(String action) {
    switch (action) {
      case 'new':
        unawaited(contacts());
      case 'resources':
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => Resources(chat: chat)),
        );
      case 'admin':
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => Organization(chat: chat)),
        );
      case 'privacy':
        unawaited(showPrivacy(context));
      case 'retry':
        unawaited(chat.start());
      case 'logout':
        unawaited(widget.logout());
    }
  }

  Widget sidebar() {
    final results =
        chat.threads.values
            .where(
              (t) =>
                  (filter == 'all' || (filter == 'groups') == t.group) &&
                  ('${t.title} ${t.target}').toLowerCase().contains(
                    query.trim().toLowerCase(),
                  ),
            )
            .toList()
          ..sort((a, b) {
            final ordering = (b.latest?['time'] as String? ?? '').compareTo(
              a.latest?['time'] as String? ?? '',
            );
            if (ordering != 0) return ordering;
            if (a.target == '#general') return -1;
            if (b.target == '#general') return 1;
            return a.title.compareTo(b.title);
          });
    final entries = <Object>[];
    final groups = <String?, List<Thread>>{};
    for (final t in results) {
      if (t.group && !chat.rooms.containsKey(t.target)) continue;
      (groups[t.group ? chat.rooms[t.target]?.department : 'direct'] ??= [])
          .add(t);
    }
    for (final scope in <String?, String>{
      null: 'Общее пространство',
      ...chat.departments,
      'direct': 'Личные сообщения',
    }.entries) {
      if (groups[scope.key] case final bucket?) {
        entries.add(scope.value);
        entries.addAll(bucket);
      }
    }
    return ColoredBox(
      color: Colors.white,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 18, 12, 8),
            child: Row(
              children: [
                PopupMenuButton<String>(
                  tooltip: 'Меню аккаунта',
                  onSelected: menu,
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      enabled: false,
                      child: Text('@${chat.nickname}'),
                    ),
                    const PopupMenuItem(
                      value: 'resources',
                      child: Text('Полезные ресурсы'),
                    ),
                    if (chat.admin)
                      const PopupMenuItem(
                        value: 'admin',
                        child: Text('Управление организацией'),
                      ),
                    const PopupMenuItem(
                      value: 'privacy',
                      child: Text('О приватности'),
                    ),
                    const PopupMenuItem(
                      value: 'retry',
                      child: Text('Переподключиться'),
                    ),
                    const PopupMenuItem(value: 'logout', child: Text('Выйти')),
                  ],
                  child: Avatar(chat.nickname, size: 38),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Чаты',
                        style: TextStyle(
                          fontSize: 26,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -.9,
                        ),
                      ),
                      Row(
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: chat.connected
                                  ? const Color(0xff43ae7b)
                                  : Colors.orange,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              chat.status,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                color: muted,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                IconButton.filledTonal(
                  tooltip: 'Новый диалог',
                  onPressed: contacts,
                  icon: const Icon(Icons.edit_outlined, size: 20),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            child: TextField(
              controller: search,
              onChanged: (v) => setState(() => query = v),
              decoration: InputDecoration(
                hintText: 'Поиск чатов',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Очистить поиск',
                        onPressed: () {
                          search.clear();
                          setState(() => query = '');
                        },
                        icon: const Icon(Icons.clear),
                      ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 12),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 12, 9),
            child: Wrap(
              children: [
                for (final item in [
                  ('all', 'Все чаты'),
                  ('groups', 'Группы'),
                  ('direct', 'Личные'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      selected: filter == item.$1,
                      label: Text(item.$2),
                      showCheckmark: false,
                      onSelected: (_) => setState(() => filter = item.$1),
                      side: BorderSide.none,
                      selectedColor: const Color(0xffdcf0fb),
                      backgroundColor: const Color(0xfff2f5f6),
                      labelStyle: TextStyle(
                        color: filter == item.$1
                            ? const Color(0xff1478ad)
                            : muted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const Divider(height: 1, color: Color(0xffe1e8eb)),
          Expanded(
            child: entries.isEmpty
                ? Center(
                    child: Text(
                      query.isEmpty ? 'Пока нет чатов' : 'Ничего не найдено',
                      style: const TextStyle(color: muted),
                    ),
                  )
                : ListView.builder(
                    itemCount: entries.length,
                    itemBuilder: (c, i) {
                      final entry = entries[i];
                      if (entry is String) {
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(18, 14, 12, 4),
                          child: Text(
                            entry,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        );
                      }
                      final t = entry as Thread, m = t.latest;
                      final preview = t.draft.isNotEmpty
                          ? 'Черновик: ${t.draft}'
                          : m != null
                          ? '${m['from'] == chat.nickname
                                ? 'Вы: '
                                : t.group
                                ? "${m['from']}: "
                                : ''}${m['attachment']?['name'] ?? m['text']}'
                          : t.group
                          ? t.topic.isNotEmpty
                                ? t.topic
                                : t.target
                          : 'Личный диалог';
                      return Material(
                        color: chat.active == t.target
                            ? const Color(0xffe3f2fa)
                            : Colors.transparent,
                        child: InkWell(
                          onTap: () => chat.open(t.target),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            child: Row(
                              children: [
                                Avatar(
                                  t.title,
                                  group: t.group,
                                  channel:
                                      chat.rooms[t.target]?.kind == 'channel',
                                  size: 48,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        t.title,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w700,
                                          fontSize: 16,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        preview,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: t.draft.isEmpty
                                              ? muted
                                              : const Color(0xffa85835),
                                          fontSize: 13,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    Text(
                                      clockLabel(m?['time']),
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: muted,
                                      ),
                                    ),
                                    if (t.unread > 0)
                                      Badge(
                                        backgroundColor: blue,
                                        label: Text('${t.unread}'),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final wide = box.maxWidth >= 760;
      final selected = chat.threads[chat.active];
      Widget list = sidebar();
      Widget detail = selected == null
          ? const ChatPaper(
              child: Center(
                child: Chip(
                  label: Text('Выберите чат для переписки'),
                  side: BorderSide.none,
                ),
              ),
            )
          : Conversation(
              key: ValueKey(selected.target),
              chat: chat,
              thread: selected,
              wide: wide,
            );
      return PopScope(
        canPop: wide || selected == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && !wide) chat.back();
        },
        child: Scaffold(
          body: SafeArea(
            child: wide
                ? Row(
                    children: [
                      SizedBox(
                        width: box.maxWidth >= 1100 ? 346 : 294,
                        child: list,
                      ),
                      const VerticalDivider(
                        width: 1,
                        thickness: 1,
                        color: Color(0xffd6e1e5),
                      ),
                      Expanded(child: detail),
                    ],
                  )
                : selected == null
                ? list
                : detail,
          ),
        ),
      );
    },
  );
}

class Conversation extends StatefulWidget {
  final Chat chat;
  final Thread thread;
  final bool wide;
  const Conversation({
    super.key,
    required this.chat,
    required this.thread,
    required this.wide,
  });
  @override
  State<Conversation> createState() => _ConversationState();
}

class _ConversationState extends State<Conversation> {
  late final TextEditingController editor;
  final scroll = ScrollController();
  final viewport = GlobalKey();
  final bubbles = <int, GlobalKey>{}, contents = <int, GlobalKey>{};
  final dwell = <Set<int>, Timer>{};
  final eligible = <int>{};
  int measuredView = -1;
  bool frameQueued = false;
  void measure() {
    if (frameQueued) return;
    frameQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      frameQueued = false;
      if (mounted) scan();
    });
  }

  Rect? rectOf(GlobalKey? key) {
    final box = key?.currentContext?.findRenderObject() as RenderBox?;
    return box != null && box.attached && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
  }

  void scan([Set<int> elapsed = const {}]) {
    final area = rectOf(viewport), visible = <int>{}, readable = <int>{};
    if (measuredView != chat.viewRevision) {
      for (final timer in dwell.values) {
        timer.cancel();
      }
      dwell.clear();
      eligible.clear();
      elapsed = const {};
      measuredView = chat.viewRevision;
    }
    bubbles.removeWhere((_, key) => key.currentContext == null);
    contents.removeWhere((_, key) => key.currentContext == null);
    if (area != null &&
        chat.isCurrent(t) &&
        chat.foreground &&
        chat.connected &&
        ModalRoute.of(context)?.isCurrent == true) {
      for (final e in bubbles.entries) {
        final row = rectOf(e.value);
        if (row == null || !area.overlaps(row)) continue;
        visible.add(e.key);
        final rect = rectOf(contents[e.key]);
        if (rect == null || !area.overlaps(rect)) continue;
        final clipped = area.intersect(rect);
        if (clipped.width >= rect.width.clamp(0, area.width) * .5 &&
            clipped.height >= rect.height.clamp(0, area.height) * .5 &&
            t.activity[e.key]?.readByMe == false) {
          readable.add(e.key);
        }
      }
    }
    dwell.removeWhere((cohort, timer) {
      cohort.retainAll(readable);
      if (cohort.isNotEmpty) return false;
      timer.cancel();
      return true;
    });
    eligible
      ..addAll(elapsed)
      ..retainAll(readable);
    final entering = readable.difference(eligible);
    for (final cohort in dwell.keys) {
      entering.removeAll(cohort);
    }
    if (entering.isNotEmpty) {
      // Rows first seen together share a deadline. At expiry remeasure geometry,
      // route and foreground; rows that left this cohort must dwell anew.
      dwell[entering] = Timer(const Duration(milliseconds: 550), () {
        dwell.remove(entering);
        if (mounted) scan(entering);
      });
    }
    unawaited(chat.showViewport(t, visible, readable: Set.of(eligible)));
  }

  bool away = false;
  void scrolled() {
    measure();
    final now = scroll.hasClients && scroll.offset > 80;
    if (now != away) setState(() => away = now);
  }

  void actions(int id) {
    final model = chat, selected = t;
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (_) => FractionallySizedBox(
          heightFactor: .8,
          child: ActivitySheet(chat: model, thread: selected, id: id),
        ),
      ),
    );
  }

  Thread get t => widget.thread;
  Chat get chat => widget.chat;
  @override
  void initState() {
    super.initState();
    editor = TextEditingController(text: t.draft);
    scroll.addListener(scrolled);
  }

  @override
  void didUpdateWidget(Conversation old) {
    super.didUpdateWidget(old);
    if (editor.text != t.draft) {
      editor.value = TextEditingValue(
        text: t.draft,
        selection: TextSelection.collapsed(offset: t.draft.length),
      );
    }
  }

  @override
  void dispose() {
    for (final timer in dwell.values) {
      timer.cancel();
    }
    scroll.removeListener(scrolled);
    editor.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> attachment() => chat.pickAndAttach(t, pickDocument);

  Widget guardedDialog(
    BuildContext c,
    Chat model,
    Thread thread,
    Widget Function() build,
  ) => ListenableBuilder(
    listenable: model,
    builder: (_, _) => model.isCurrent(thread) && mounted
        ? build()
        : AlertDialog(
            title: const Text('Чат недоступен'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('Закрыть'),
              ),
            ],
          ),
  );
  Future<void> confirmLeave() async {
    final model = chat, thread = t;
    final leave = await showDialog<bool>(
      context: context,
      builder: (c) => guardedDialog(
        c,
        model,
        thread,
        () => AlertDialog(
          title: Text(t.group ? 'Покинуть группу?' : 'Закрыть диалог?'),
          content: Text(
            'Чат «${t.title}» закроется на этом устройстве. История останется на сервере.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(t.group ? 'Покинуть' : 'Закрыть'),
            ),
          ],
        ),
      ),
    );
    if (mounted && leave == true && chat.isCurrent(t)) chat.leave(t);
  }

  void info() {
    final model = chat, thread = t;
    showDialog<void>(
      context: context,
      builder: (c) => guardedDialog(
        c,
        model,
        thread,
        () => AlertDialog(
          title: Text(t.title),
          content: SizedBox(
            width: 300,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    t.group ? t.target : '@${t.target}',
                    style: const TextStyle(color: muted),
                  ),
                  if (t.group) ...[
                    const SizedBox(height: 16),
                    Text('Участники в сети · ${t.members.length}'),
                    for (final member in t.members.toList()..sort())
                      ListTile(
                        leading: Avatar(member, size: 30),
                        title: Text(member),
                        onTap: member == chat.nickname
                            ? null
                            : () {
                                Navigator.pop(c);
                                chat.open(member);
                              },
                      ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(c);
                unawaited(showPrivacy(context));
              },
              child: const Text('О приватности'),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(c);
                unawaited(confirmLeave());
              },
              child: Text(t.group ? 'Покинуть группу' : 'Закрыть диалог'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('Готово'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ModalRoute.isCurrentOf(
      context,
    ); // Register for routes covering or revealing this viewport.
    measure();
    final messages = t.messages;
    final indices = {
      for (var i = 0; i < messages.length; i++)
        messages[i]['id'] as int: messages.length - 1 - i,
    };
    final bytes = utf8.encode(editor.text).length;
    final valid =
        editor.text.trim().isNotEmpty &&
        bytes <= 350 &&
        !RegExp(r'[\x00-\x1f\x7f]').hasMatch(editor.text);
    final readOnly = !chat.canWrite(t);
    final online = chat.connected;
    return Column(
      children: [
        Material(
          color: Colors.white,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 12, 10),
            child: Row(
              children: [
                if (!widget.wide)
                  IconButton(
                    tooltip: 'Назад к чатам',
                    onPressed: chat.back,
                    icon: const Icon(Icons.arrow_back),
                  ),
                Avatar(
                  t.title,
                  group: t.group,
                  channel: chat.rooms[t.target]?.kind == 'channel',
                  size: 40,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: InkWell(
                    onTap: info,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t.title,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 17,
                          ),
                        ),
                        Text(
                          t.group && t.topic.isNotEmpty
                              ? t.topic
                              : !online
                              ? chat.status
                              : t.group
                              ? t.joined
                                    ? 'Участников в сети: ${t.members.length}'
                                    : 'Подключение к группе…'
                              : 'Личный диалог',
                          style: const TextStyle(color: muted, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Информация о чате',
                  onPressed: info,
                  icon: const Icon(Icons.info_outline),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: ChatPaper(
            key: viewport,
            child: messages.isEmpty
                ? Center(
                    child: t.loading
                        ? const CircularProgressIndicator()
                        : const Chip(
                            label: Text('В этом чате пока нет сообщений'),
                            side: BorderSide.none,
                          ),
                  )
                : ListView.builder(
                    reverse: true,
                    controller: scroll,
                    findChildIndexCallback: (key) =>
                        key is ValueKey<int> ? indices[key.value] : null,
                    padding: EdgeInsets.symmetric(
                      horizontal: widget.wide ? 26 : 12,
                      vertical: 14,
                    ),
                    itemCount: messages.length + (t.before != null ? 1 : 0),
                    itemBuilder: (context, rev) {
                      if (rev == messages.length) {
                        return Center(
                          child: TextButton(
                            onPressed: t.loading
                                ? null
                                : () => chat.history(t, older: true),
                            child: const Text('Более ранние сообщения'),
                          ),
                        );
                      }
                      final i = messages.length - 1 - rev, m = messages[i];
                      final date = dateLabel(m['time']);
                      return Column(
                        key: ValueKey<int>(m['id']),
                        children: [
                          if (i == 0 ||
                              date != dateLabel(messages[i - 1]['time']))
                            Container(
                              margin: const EdgeInsets.symmetric(vertical: 12),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xff75938b),
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Text(
                                date,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          MessageBubble(
                            key: bubbles.putIfAbsent(
                              m['id'] as int,
                              GlobalKey.new,
                            ),
                            contentKey: m['from'] == chat.nickname
                                ? null
                                : contents.putIfAbsent(m['id'], GlobalKey.new),
                            activity: t.activity[m['id']],
                            actions: () => actions(m['id']),
                            direct: () => chat.open(m['from']),
                            toggle: (emoji, active) =>
                                chat.react(t, m['id'], emoji, active),
                            message: m,
                            own: m['from'] == chat.nickname,
                            group: t.group,
                            download: (f) async {
                              try {
                                await saveDocument(chat.api, f);
                              } catch (e) {
                                chat.complain(e);
                              }
                            },
                          ),
                        ],
                      );
                    },
                  ),
          ),
        ),
        if (away)
          Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              tooltip: 'К последнему сообщению',
              icon: const Icon(Icons.arrow_downward),
              onPressed: () => scroll.animateTo(
                0,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
              ),
            ),
          ),
        if (!readOnly && bytes > 300)
          Text(
            '${bytes > 350 ? 'Сообщение слишком длинное · ' : ''}$bytes / 350 байт',
          ),
        Material(
          color: Colors.white,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: readOnly
                ? const Padding(
                    padding: EdgeInsets.all(10),
                    child: Text(
                      'Только для чтения',
                      style: TextStyle(color: muted),
                    ),
                  )
                : Row(
                    children: [
                      IconButton(
                        tooltip: 'Прикрепить документ',
                        onPressed: chat.canSend(t) ? attachment : null,
                        icon: const Icon(Icons.attach_file_rounded),
                      ),
                      Expanded(
                        child: TextField(
                          controller: editor,
                          onChanged: (s) {
                            setState(() => t.draft = s);
                          },
                          onSubmitted: (_) => chat.send(t, editor.text),
                          textInputAction: TextInputAction.send,
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: online
                                ? 'Сообщение'
                                : 'Нет связи с сервером',
                            fillColor: Colors.white,
                          ),
                        ),
                      ),
                      IconButton.filled(
                        tooltip: 'Отправить',
                        onPressed: chat.canSend(t) && valid
                            ? () => chat.send(t, editor.text)
                            : null,
                        icon: chat.busy
                            ? const SizedBox.square(
                                dimension: 17,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.send_rounded, size: 20),
                      ),
                    ],
                  ),
          ),
        ),
      ],
    );
  }
}

class MessageBubble extends StatelessWidget {
  final Json message;
  final Key? contentKey;
  final bool own, group;
  final MessageActivity? activity;
  final VoidCallback actions, direct;
  final void Function(String, bool) toggle;
  final void Function(Json) download;
  const MessageBubble({
    super.key,
    required this.message,
    required this.own,
    required this.group,
    required this.download,
    required this.actions,
    required this.direct,
    required this.toggle,
    this.activity,
    this.contentKey,
  });
  @override
  Widget build(BuildContext context) {
    final file = message['attachment'] as Json?;
    return Align(
      alignment: own ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: (MediaQuery.sizeOf(context).width * .74).clamp(150, 510),
        ),
        margin: const EdgeInsets.symmetric(vertical: 2),
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 5),
        decoration: BoxDecoration(
          color: own ? const Color(0xffd5f6bc) : Colors.white,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(15),
            topRight: const Radius.circular(15),
            bottomLeft: Radius.circular(own ? 15 : 3),
            bottomRight: Radius.circular(own ? 3 : 15),
          ),
          boxShadow: const [
            BoxShadow(
              color: Color(0x16000000),
              offset: Offset(0, 1),
              blurRadius: 1,
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (group && !own)
              Tooltip(
                message: 'Написать ${message['from']}',
                child: InkWell(
                  onTap: direct,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      message['from'],
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xff277e99),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            if (file != null)
              TextButton.icon(
                key: contentKey,
                onPressed: () => download(file),
                icon: const Icon(Icons.file_download_outlined),
                label: Text("${file['name']} · ${fileSize(file['size'])}"),
              ),
            if (file == null || message['text'] != 'Документ')
              SelectableText(
                message['text'],
                key: file == null ? contentKey : null,
                style: const TextStyle(fontSize: 15, height: 1.35),
              ),
            if (activity?.reactions.isNotEmpty ?? false)
              Wrap(
                spacing: 6,
                children: [
                  for (final r in activity!.reactions)
                    FilterChip(
                      label: Text('${r.emoji} ${r.count}'),
                      selected: r.mine,
                      showCheckmark: false,
                      onSelected: (_) => toggle(r.emoji, !r.mine),
                    ),
                ],
              ),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              children: [
                IconButton(
                  tooltip: 'Действия с сообщением',
                  icon: const Icon(Icons.add_reaction_outlined, size: 17),
                  visualDensity: VisualDensity.compact,
                  onPressed: actions,
                ),
                Tooltip(
                  message: 'Кто прочитал: ${activity?.readCount ?? 'загрузка'}',
                  child: TextButton.icon(
                    onPressed: actions,
                    icon: const Icon(Icons.visibility_outlined, size: 16),
                    label: Text('${activity?.readCount ?? '—'}'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      minimumSize: const Size(40, 36),
                    ),
                  ),
                ),
                Text(
                  clockLabel(message['time']),
                  style: const TextStyle(fontSize: 10, color: muted),
                ),
                if (own) ...[
                  const SizedBox(width: 3),
                  const Tooltip(
                    message: 'Сохранено на сервере',
                    child: Icon(
                      Icons.check,
                      size: 14,
                      color: Color(0xff579053),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}
