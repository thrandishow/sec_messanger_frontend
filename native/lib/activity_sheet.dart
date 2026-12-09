import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'chat.dart';
import 'design.dart';
import 'workspace.dart';

class ActivitySheet extends StatefulWidget {
  final Chat chat;
  final Thread thread;
  final int id;
  const ActivitySheet({
    super.key,
    required this.chat,
    required this.thread,
    required this.id,
  });
  @override
  State<ActivitySheet> createState() => _ActivitySheetState();
}

class _ActivitySheetState extends State<ActivitySheet> {
  Json? detail;
  String? error;
  (int, int)? revision;
  int request = 0;
  bool sending = false;
  Chat get chat => widget.chat;
  Thread get t => widget.thread;
  int get id => widget.id;
  @override
  void initState() {
    super.initState();
    chat.watchDetail(t, id, true);
    chat.addListener(update);
    if (t.activity[id] == null) {
      unawaited(
        chat.refreshActivity(t, [id]).then((_) {
          if (mounted && revision == null) update();
        }),
      );
    } else {
      update();
    }
  }

  @override
  void dispose() {
    chat.watchDetail(t, id, false);
    chat.removeListener(update);
    super.dispose();
  }

  void update() {
    final current = (chat.directoryRevision, t.activityRevision[id] ?? 0);
    if (!chat.isCurrent(t) || !chat.foreground || !chat.connected) {
      request++;
      revision = null;
      detail = null;
      if (mounted) setState(() {});
      return;
    }
    if (current != revision) {
      revision = current;
      unawaited(load());
    } else if (mounted) {
      setState(() {});
    }
  }

  Future<void> load() async {
    final seq = ++request;
    setState(() {
      error = null;
      detail = null;
    });
    try {
      final result = await chat.activityDetail(t, id);
      if (mounted && request == seq) setState(() => detail = result);
    } catch (e) {
      if (mounted && request == seq) setState(() => error = errorMessage(e));
    }
  }

  Future<void> reaction(String emoji, bool active) async {
    setState(() => sending = true);
    await chat.react(t, id, emoji, active);
    if (mounted) setState(() => sending = false);
  }

  @override
  Widget build(BuildContext context) {
    final accessible = chat.isCurrent(t) && chat.foreground && chat.connected;
    final summary = t.activity[id];
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Активность сообщения',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 10),
            if (!accessible)
              const Text('Сообщение недоступно.')
            else ...[
              Wrap(
                spacing: 6,
                runSpacing: 2,
                children: [
                  for (final emoji in reactionPalette)
                    Builder(
                      builder: (_) {
                        final own =
                            summary?.reactions.any(
                              (r) => r.emoji == emoji && r.mine,
                            ) ??
                            false;
                        return FilterChip(
                          label: Text(emoji),
                          selected: own,
                          tooltip:
                              '${own ? 'Снять' : 'Добавить'} реакцию $emoji',
                          onSelected: !sending && summary != null
                              ? (_) => reaction(emoji, !own)
                              : null,
                        );
                      },
                    ),
                ],
              ),
              if (error != null)
                ListTile(
                  title: Text(error!),
                  trailing: IconButton(
                    tooltip: 'Повторить',
                    onPressed: load,
                    icon: const Icon(Icons.refresh),
                  ),
                )
              else if (detail == null)
                const LinearProgressIndicator()
              else ...[
                const Divider(),
                Text(
                  'Прочитали · ${rows(detail!, 'readers').length}',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                if (rows(detail!, 'readers').isEmpty)
                  const Text('Пока никто не прочитал сообщение.'),
                for (final r in rows(detail!, 'readers'))
                  ListTile(
                    dense: true,
                    title: Text(r['nickname']),
                    subtitle: Text(
                      '${dateLabel(r['readAt'])} · ${clockLabel(r['readAt'])}',
                    ),
                  ),
                if (rows(detail!, 'reactions').isEmpty)
                  const Text('Реакций пока нет.'),
                for (final group in rows(detail!, 'reactions')) ...[
                  Text(
                    'Реакция ${group['emoji']}',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  for (final u in rows(group, 'users'))
                    ListTile(dense: true, title: Text(u['nickname'])),
                ],
              ],
            ],
          ],
        ),
      ),
    );
  }
}
