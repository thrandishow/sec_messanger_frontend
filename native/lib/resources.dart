import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'chat.dart';
import 'design.dart';
import 'files.dart';
import 'resource_data.dart';
import 'resource_editor.dart';

class Resources extends StatefulWidget {
  final Chat chat;
  const Resources({super.key, required this.chat});
  @override
  State<Resources> createState() => _ResourcesState();
}

class _ResourcesState extends State<Resources> {
  late final repo = ResourceApi(widget.chat.api);
  ResourceCatalog? catalog;
  String query = '', kind = 'all', sort = 'position';
  String? error;
  int revision = 0, request = 0;
  bool loading = false, reviewRequired = false;
  final expanded = <String>{};
  bool get canManage => widget.chat.moderator && catalog?.structured == true;
  @override
  void initState() {
    super.initState();
    revision = widget.chat.catalogRevision;
    widget.chat.addListener(changed);
    unawaited(refresh());
  }

  @override
  void dispose() {
    widget.chat.removeListener(changed);
    super.dispose();
  }

  void changed() {
    if (!mounted) return;
    if (!widget.chat.sessionActive) {
      request++;
      setState(() {
        catalog = null;
        loading = false;
        error = codes['UNAUTHORIZED'];
      });
      return;
    }
    if (revision == widget.chat.catalogRevision) return;
    revision = widget.chat.catalogRevision;
    unawaited(refresh(clear: true));
  }

  Future<void> refresh({bool clear = false}) async {
    if (!widget.chat.sessionActive) return;
    final seq = ++request;
    setState(() {
      loading = true;
      error = null;
      if (clear) catalog = null;
    });
    try {
      final result = await repo.fetch();
      if (mounted && seq == request) setState(() => catalog = result);
    } catch (e) {
      if (mounted && seq == request) {
        setState(() {
          catalog = null;
          error = errorMessage(e);
        });
      }
    } finally {
      if (mounted && seq == request) setState(() => loading = false);
    }
  }

  Future<void> edit({
    required bool folder,
    Json? existing,
    String? parent,
  }) async {
    final snapshot = catalog;
    if (!canManage || snapshot == null) return;
    if (reviewRequired) setState(() => reviewRequired = false);
    final result = await showDialog<ResourceEditResult>(
      context: context,
      builder: (_) => ResourceEditor(
        chat: widget.chat,
        folders: snapshot.folders,
        folder: folder,
        existing: existing,
        parent: parent,
      ),
    );
    if (!mounted || result == null || !widget.chat.sessionActive) return;
    if (result == ResourceEditResult.stale) {
      setState(() => reviewRequired = true);
    }
    await refresh(clear: result != ResourceEditResult.saved);
  }

  Future<void> remove(String collection, String id, String name) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Подтвердите удаление'),
        content: Text(name),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted || !canManage) return;
    try {
      if (collection == 'legacy') {
        await widget.chat.api.post(
          '/api/resources/${Uri.encodeComponent(id)}/delete',
          {},
        );
      } else {
        await repo.remove(collection, id);
      }
      if (mounted) await refresh();
    } catch (e) {
      if (mounted) setState(() => error = errorMessage(e));
    }
  }

  Future<void> open(Json item) async {
    try {
      final file = item['file'] as Json?;
      if (file != null) {
        await saveDocument(widget.chat.api, file);
        return;
      }
      final uri = resourceLink(item['url'] ?? '');
      if (uri == null) throw const ClientError('Недопустимый адрес ссылки.');
      final action = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(item['title']),
          content: SingleChildScrollView(child: SelectableText(uri.toString())),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, 'copy'),
              child: const Text('Копировать'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, 'open'),
              child: const Text('Открыть в браузере'),
            ),
          ],
        ),
      );
      if (!mounted || !widget.chat.sessionActive || action == null) return;
      if (action == 'copy') {
        await Clipboard.setData(ClipboardData(text: uri.toString()));
      }
      if (action == 'open' &&
          !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        throw const ClientError('Не удалось открыть ссылку.');
      }
    } catch (e) {
      if (mounted) setState(() => error = errorMessage(e));
    }
  }

  PopupMenuButton<String> menu(Json object, bool folder) =>
      PopupMenuButton<String>(
        tooltip: 'Управление',
        onSelected: (v) {
          if (v == 'edit') unawaited(edit(folder: folder, existing: object));
          if (v == 'delete') {
            unawaited(
              remove(
                folder ? 'folders' : 'items',
                object['id'],
                object[folder ? 'name' : 'title'],
              ),
            );
          }
        },
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'edit', child: Text('Изменить')),
          PopupMenuItem(value: 'delete', child: Text('Удалить')),
        ],
      );
  bool match(Iterable<dynamic> fields) =>
      fields.join(' ').toLowerCase().contains(query.trim().toLowerCase());
  List<Widget> tree(ResourceCatalog data) {
    final entries = <Widget>[];
    final byFolder = <String, List<Json>>{};
    for (final i in data.items) {
      (byFolder[i['folderId']] ??= []).add(i);
    }
    for (final f in data.folders) {
      final id = f['id'] as String, dept = f['department'] as String?;
      final scope =
          widget.chat.departments[dept] ?? dept ?? 'Общее пространство';
      final matches = (byFolder[id] ?? [])
          .where(
            (i) =>
                (kind == 'all' ||
                    kind == (i['file'] != null ? 'file' : 'link')) &&
                match([
                  f['name'],
                  scope,
                  i['title'],
                  i['description'],
                  i['type'],
                  i['url'],
                  i['file']?['name'],
                  ...(i['tags'] as List),
                ]),
          )
          .toList();
      if (sort == 'title') {
        matches.sort(
          (a, b) => (a['title'] as String).toLowerCase().compareTo(
            (b['title'] as String).toLowerCase(),
          ),
        );
      }
      final filtering = query.trim().isNotEmpty || kind != 'all';
      if (filtering &&
          matches.isEmpty &&
          !(kind == 'all' && match([f['name'], scope]))) {
        continue;
      }
      final show = expanded.contains(id) || filtering;
      entries.add(
        ListTile(
          leading: Icon(show ? Icons.folder_open : Icons.folder_outlined),
          title: Text(f['name']),
          subtitle: Text('$scope · ${matches.length}'),
          onTap: () => setState(() {
            if (!expanded.remove(id)) expanded.add(id);
          }),
          trailing: canManage
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Добавить ресурс',
                      onPressed: () => edit(folder: false, parent: id),
                      icon: const Icon(Icons.add),
                    ),
                    menu(f, true),
                  ],
                )
              : Icon(show ? Icons.expand_less : Icons.expand_more),
        ),
      );
      if (show) {
        for (final i in matches) {
          final file = i['file'] as Json?,
              tags = (i['tags'] as List).map((tag) => '#$tag').join(' ');
          entries.add(
            Padding(
              padding: const EdgeInsets.only(left: 14),
              child: ListTile(
                leading: Icon(
                  file == null ? Icons.link : Icons.description_outlined,
                ),
                title: Text(i['title']),
                subtitle: Text(
                  [
                    i['type'],
                    if ((i['description'] as String).isNotEmpty)
                      i['description'],
                    if (file != null)
                      '${file['name']} · ${fileSize(file['size'])}',
                    if (tags.isNotEmpty) tags,
                  ].join(' · '),
                ),
                onTap: () => open(i),
                trailing: canManage ? menu(i, false) : null,
              ),
            ),
          );
        }
      }
    }
    if (kind != 'link') {
      for (final f in data.files.where((f) => match([f['name']]))) {
        entries.add(
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: Text(f['name']),
            subtitle: Text(fileSize(f['size'])),
            onTap: () => open({'file': f}),
            trailing: canManage
                ? IconButton(
                    tooltip: 'Удалить документ',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => remove('legacy', f['id'], f['name']),
                  )
                : null,
          ),
        );
      }
    }
    return entries;
  }

  @override
  Widget build(BuildContext context) {
    final entries = catalog == null ? <Widget>[] : tree(catalog!);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Полезные ресурсы'),
        actions: [
          IconButton(
            tooltip: 'Обновить',
            onPressed: loading ? null : refresh,
            icon: const Icon(Icons.refresh),
          ),
          if (canManage)
            IconButton(
              tooltip: 'Новая папка',
              onPressed: () => edit(folder: true),
              icon: const Icon(Icons.create_new_folder_outlined),
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: TextField(
                decoration: const InputDecoration(
                  hintText: 'Поиск по ресурсам',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (v) => setState(() => query = v),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final k in {
                            'all': 'Все',
                            'file': 'Файлы',
                            'link': 'Ссылки',
                          }.entries)
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: ChoiceChip(
                                label: Text(k.value),
                                showCheckmark: false,
                                selected: kind == k.key,
                                onSelected: (_) => setState(() => kind = k.key),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Сортировка',
                    icon: const Icon(Icons.sort),
                    onSelected: (v) => setState(() => sort = v),
                    itemBuilder: (_) => [
                      for (final e in {
                        'position': 'Заданный порядок',
                        'title': 'По названию',
                      }.entries)
                        CheckedPopupMenuItem(
                          value: e.key,
                          checked: sort == e.key,
                          child: Text(e.value),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (loading) const LinearProgressIndicator(),
            if (reviewRequired)
              const ListTile(
                title: Text(
                  'Изменения не сохранены: ресурс или папка изменились. '
                  'Откройте форму заново и проверьте доступ и источник (ссылку или файл).',
                ),
              ),
            if (error != null) ListTile(title: Text(error!)),
            Expanded(
              child: entries.isEmpty
                  ? Center(child: Text(loading ? 'Загрузка…' : 'Нет ресурсов'))
                  : ListView(children: entries),
            ),
          ],
        ),
      ),
    );
  }
}
