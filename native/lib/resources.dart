import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'chat.dart';
import 'design.dart';
import 'resource_data.dart';
import 'resource_editor.dart';
import 'room_picker.dart' show departmentLabels;
import 'workspace.dart' show rows;

typedef _LinkView = ({String title, String url, String scope});

class Resources extends StatefulWidget {
  final Chat chat;
  const Resources({super.key, required this.chat});
  @override
  State<Resources> createState() => _ResourcesState();
}

class _ResourcesState extends State<Resources> {
  late final repo = ResourceApi(widget.chat.api);
  ResourceCatalog? catalog;
  // A picker can return before resume, or while a read is being superseded.
  // Wait for the installed foreground catalog, not one particular HTTP request.
  Completer<void>? editorRead;
  Future<void> waitForEditorCatalog() async {
    while (mounted &&
        widget.chat.moderator &&
        (!widget.chat.foreground || loading)) {
      await (editorRead ??= Completer<void>()).future;
    }
  }

  void finishEditorRead() {
    editorRead?.complete();
    editorRead = null;
  }

  String query = '', kind = 'all', sort = 'position';
  String scopeFilter = '', typeFilter = '', tagFilter = '';
  bool catalogPrompt = false;
  String? previousRole;
  late bool wasForeground;
  final collapsedMatches = <String>{};
  void changeFilters(VoidCallback change) => setState(() {
    collapsedMatches.clear();
    change();
  });
  final search = TextEditingController();
  bool get filtered =>
      query.trim().isNotEmpty ||
      kind != 'all' ||
      scopeFilter.isNotEmpty ||
      typeFilter.isNotEmpty ||
      tagFilter.isNotEmpty;
  String fold(String s) => s.trim().toLowerCase();
  int byText(String a, String b) =>
      fold(a).replaceAll('ё', 'е').compareTo(fold(b).replaceAll('ё', 'е'));
  void clearFilters() => changeFilters(() {
    search.clear();
    query = scopeFilter = typeFilter = tagFilter = '';
    kind = 'all';
    sort = 'position';
  });
  Future<void> advanced() async {
    var s = scopeFilter, t = typeFilter, g = tagFilter;
    final opened = catalog;
    if (opened == null) return;
    Map<String, String> choices(Iterable<String> values) {
      final names = <String, String>{};
      for (final v in values.toList()..sort(byText)) {
        if (v.trim().isNotEmpty) names.putIfAbsent(fold(v), () => v);
      }
      return names;
    }

    final types = choices(opened.items.map((i) => i['type'] as String));
    final tags = choices(
      opened.items.expand((i) => (i['tags'] as List).cast<String>()),
    );
    catalogPrompt = true;
    final apply = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) {
          Widget field(
            String label,
            Map<String, String> options,
            String value,
            ValueChanged<String> change,
          ) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: DropdownButtonFormField<String>(
              decoration: InputDecoration(labelText: label),
              initialValue: options.containsKey(value) ? value : null,
              hint: const Text('Выберите значение'),
              isExpanded: true,
              items: [
                for (final e in options.entries)
                  DropdownMenuItem(
                    value: e.key,
                    child: Text(e.value, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (v) {
                if (v != null) set(() => change(v));
              },
            ),
          );
          return AlertDialog(
            title: const Text('Фильтры'),
            content: SizedBox(
              width: 360,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    field(
                      'Область',
                      {
                        '': 'Все доступные',
                        'global': 'Вся организация',
                        ...departmentLabels(widget.chat.departments),
                      },
                      s,
                      (v) => s = v,
                    ),
                    field('Тип', {'': 'Все типы', ...types}, t, (v) => t = v),
                    field('Тег', {'': 'Все теги', ...tags}, g, (v) => g = v),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Применить'),
              ),
            ],
          );
        },
      ),
    );
    catalogPrompt = false;
    if (mounted &&
        apply == true &&
        widget.chat.sessionActive &&
        identical(opened, catalog)) {
      changeFilters(() {
        scopeFilter = s;
        typeFilter = t;
        tagFilter = g;
      });
    }
  }

  String? error;
  int revision = 0, request = 0;
  bool loading = false, reviewRequired = false;
  final expanded = <String>{};
  bool get canManage => widget.chat.moderator && catalog?.structured == true;
  @override
  void initState() {
    super.initState();
    revision = widget.chat.catalogRevision;
    previousRole = widget.chat.user['role'] as String?;
    wasForeground = widget.chat.foreground;
    widget.chat.addListener(changed);
    unawaited(refresh());
  }

  @override
  void dispose() {
    finishEditorRead();
    search.dispose();
    widget.chat.removeListener(changed);
    super.dispose();
  }

  void changed() {
    if (!mounted) return;
    final revoked = !widget.chat.sessionActive;
    final role = widget.chat.user['role'] as String?;
    final roleChanged = previousRole != role;
    final focusChanged = wasForeground != widget.chat.foreground;
    previousRole = role;
    wasForeground = widget.chat.foreground;
    if (revoked ||
        roleChanged ||
        catalogPrompt &&
            (focusChanged || revision != widget.chat.catalogRevision)) {
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) {
        Navigator.of(context).popUntil((r) => r == route || r.isFirst);
      }
    }
    if (revoked || roleChanged) finishEditorRead();
    if (revoked || !wasForeground) {
      if (!revoked && !focusChanged) return;
      request++;
      setState(() {
        catalog = null;
        loading = false;
        error = revoked ? codes['UNAUTHORIZED'] : null;
      });
      return;
    }
    if (!roleChanged &&
        !focusChanged &&
        revision == widget.chat.catalogRevision) {
      return;
    }
    revision = widget.chat.catalogRevision;
    unawaited(refresh());
  }

  Future<ResourceCatalog?> refresh({String? warning}) async {
    if (!widget.chat.sessionActive || !widget.chat.foreground) return null;
    final seq = ++request;
    setState(() {
      loading = true;
      error = warning;
      catalog = null;
    });
    try {
      final result = await repo.fetch();
      if (!mounted || seq != request || !widget.chat.sessionActive) return null;
      setState(() => catalog = result);
      return result;
    } catch (e) {
      if (mounted && seq == request) {
        setState(() {
          catalog = null;
          error = [?warning, errorMessage(e)].join(' ');
        });
      }
      return null;
    } finally {
      if (mounted && seq == request) {
        setState(() => loading = false);
        finishEditorRead();
      }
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
        originalCatalog: snapshot,
        currentCatalog: () => catalog,
        waitForCatalog: waitForEditorCatalog,
        folder: folder,
        existing: existing,
        parent: parent,
      ),
    );
    if (!mounted || result == null || !widget.chat.sessionActive) return;
    if (result == ResourceEditResult.stale) {
      setState(() => reviewRequired = true);
    }
    await refresh(
      warning: result == ResourceEditResult.denied
          ? 'Недостаточно прав для сохранения. Проверьте обновлённый каталог.'
          : null,
    );
  }

  Future<void> remove(
    bool folder,
    String? id,
    String name,
    int? expectedRevision,
  ) async {
    if (!canManage) return;
    if (id == null || id.isEmpty || expectedRevision == null) {
      setState(() => error = missingResourceRevision);
      return;
    }
    final snapshot = catalog;
    catalogPrompt = true;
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
    catalogPrompt = false;
    if (yes != true ||
        !mounted ||
        !canManage ||
        !identical(snapshot, catalog)) {
      return;
    }
    try {
      await repo.deleteIfCurrent(
        folder: folder,
        id: id,
        expectedRevision: expectedRevision,
      );
      if (mounted && widget.chat.sessionActive) await refresh();
    } catch (e) {
      if (!mounted || !widget.chat.moderator) return;
      if (e is ClientError && [403, 404, 405, 409, 501].contains(e.status)) {
        final message = switch (e.status) {
          403 =>
            'Недостаточно прав для удаления. Проверьте обновлённый каталог.',
          409 when e.code == 'FOLDER_NOT_EMPTY' =>
            'Папка не пуста: сначала перенесите или удалите её материалы.',
          409 => 'Запись изменилась. Проверьте её в каталоге перед повторным удалением.',
          _ => 'Удаление не выполнено. Если запись всё ещё видна, для безопасного удаления требуется обновление сервера.',
        };
        await refresh(warning: message);
      } else {
        setState(() => error = errorMessage(e));
      }
    }
  }

  _LinkView linkView(
    ResourceCatalog data,
    ResourceTarget target,
    Map<String, String> names,
  ) {
    final folder = data.folders.singleWhere((f) => f['id'] == target.folderId);
    final audience = resourceAudience(names, target.department);
    return (
      title: target.title,
      url: target.url!,
      scope:
          'Папка: ${folder['name']} (${target.folderId})\nКому доступно: $audience',
    );
  }

  Future<_LinkView> checkedLinkView(
    ResourceCatalog data,
    ResourceTarget target,
  ) async {
    final channel = target.department;
    if (channel == null) return linkView(data, target, const {});
    // The catalog authorizes the immutable channel, not its display name.
    final directory = await widget.chat.api.get('/api/directory');
    final name = rows(directory, 'departments')
        .where((d) => d['channel'] == channel)
        .singleOrNull?['name'];
    if (name is! String || name.trim().isEmpty) {
      throw const ClientError('Не удалось подтвердить отдел. Обновите каталог.');
    }
    return linkView(data, target, {channel: name});
  }

  Future<String?> linkAction(_LinkView link, {_LinkView? before}) async {
    catalogPrompt = true;
    try {
      return await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(before == null ? link.title : 'Материал изменился'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (before != null) ...[
                  const Text(
                    'Проверьте обновлённый каталог: адрес и доступ могли измениться.',
                  ),
                  const SizedBox(height: 12),
                  Text('Было: ${before.title}'),
                  Text(before.url, textDirection: TextDirection.ltr),
                  Text(before.scope),
                  const SizedBox(height: 12),
                  Text('Теперь: ${link.title}'),
                ],
                Text(link.url, textDirection: TextDirection.ltr),
                Text(link.scope),
              ],
            ),
          ),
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
    } finally {
      catalogPrompt = false;
    }
  }

  Future<void> open(
    ResourceCatalog snapshot, {
    String? itemId,
    String? legacyFileId,
  }) async {
    var displayed = snapshot;
    bool current() =>
        mounted &&
        widget.chat.sessionActive &&
        widget.chat.foreground &&
        identical(displayed, catalog) &&
        ModalRoute.of(context)?.isCurrent == true;
    ResourceTarget? target(ResourceCatalog c) =>
        c.target(itemId: itemId, legacyFileId: legacyFileId);
    if (!current()) return;
    try {
      var selected =
          target(snapshot) ??
          (throw const ClientError('Материал недоступен. Обновите каталог.'));
      var link = selected.url == null
          ? null
          : linkView(snapshot, selected, widget.chat.departments);
      _LinkView? before;
      while (current()) {
        final file = selected.file;
        Uri? uri;
        String? action;
        Uint8List? bytes;
        if (link != null) {
          uri = resourceLink(link.url);
          if (uri == null) {
            throw const ClientError('Недопустимый адрес ссылки.');
          }
          action = await linkAction(link, before: before);
          if (action == null) return;
        } else {
          bytes = await widget.chat.api.download(file!.id);
        }
        // Socket hints can be missed. Each consent, including a changed link,
        // needs a fresh authorized read before handing anything to the OS.
        if (!current()) return;
        final verified = await refresh();
        if (verified == null) return;
        displayed = verified;
        if (!current()) return;
        final next = target(verified);
        final nextLink =
            link != null &&
                next != null &&
                next.url != null &&
                resourceLink(next.url!) != null
            ? await checkedLinkView(verified, next)
            : null;
        if (!current()) return;
        if (next != selected || nextLink != link) {
          if (next != null && nextLink != null) {
            before = link;
            selected = next;
            link = nextLink;
            continue; // never carry the previous open/copy action forward
          }
          setState(
            () => error = 'Материал или доступ изменились. Проверьте обновлённый каталог.',
          );
          return;
        }
        if (file != null) {
          if (bytes!.length != file.size) {
            throw const ClientError(
              'Размер файла изменился. Обновите каталог.',
            );
          }
          await FilePicker.saveFile(
            dialogTitle: 'Сохранить документ',
            fileName: file.name,
            bytes: bytes,
          );
        } else if (action == 'copy') {
          await Clipboard.setData(ClipboardData(text: link!.url));
        } else if (action == 'open' &&
            !await launchUrl(uri!, mode: LaunchMode.externalApplication)) {
          throw const ClientError('Не удалось открыть ссылку.');
        }
        return;
      }
    } catch (e) {
      if (current()) setState(() => error = errorMessage(e));
    }
  }

  PopupMenuButton<String> menu(Json object, bool folder, String description) {
    final id = object['id'] as String?;
    final expectedRevision = resourceRevision(object['revision']);
    final opened = catalog;
    return PopupMenuButton<String>(
      tooltip: 'Управление',
      onOpened: () => catalogPrompt = true,
      onCanceled: () => catalogPrompt = false,
      onSelected: (v) {
        catalogPrompt = false;
        if (!mounted || !canManage || !identical(opened, catalog)) return;
        if (v == 'edit') unawaited(edit(folder: folder, existing: object));
        if (v == 'delete') {
          unawaited(remove(folder, id, description, expectedRevision));
        }
      },
      itemBuilder: (_) => const [
        PopupMenuItem(value: 'edit', child: Text('Изменить')),
        PopupMenuItem(value: 'delete', child: Text('Удалить')),
      ],
    );
  }

  bool match(Iterable<dynamic> fields) =>
      fields.whereType<String>().any((v) => fold(v).contains(fold(query)));
  List<Widget> tree(ResourceCatalog data) {
    final entries = <Widget>[];
    final departments = departmentLabels(widget.chat.departments);
    final byFolder = <String, List<Json>>{};
    for (final i in data.items) {
      (byFolder[i['folderId']] ??= []).add(i);
    }
    final folders = [...data.folders]
      ..sort((a, b) {
        final order = ((a['position'] as int?) ?? 0).compareTo(
          (b['position'] as int?) ?? 0,
        );
        if (order != 0) return order;
        final name = byText(a['name'], b['name']);
        return name != 0 ? name : byText(a['id'], b['id']);
      });
    for (final f in folders) {
      final id = f['id'] as String, dept = f['department'] as String?;
      if (scopeFilter.isNotEmpty && (dept ?? 'global') != scopeFilter) continue;
      final scope = departments[dept] ?? dept ?? 'Общее пространство';
      final label = data.folderLabels[id]!;
      final matches = (byFolder[id] ?? [])
          .where(
            (i) =>
                (kind == 'all' ||
                    kind == (i['file'] != null ? 'file' : 'link')) &&
                (typeFilter.isEmpty || fold(i['type']) == typeFilter) &&
                (tagFilter.isEmpty ||
                    (i['tags'] as List).any((tag) => fold(tag) == tagFilter)) &&
                match([
                  label,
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
      matches.sort((a, b) {
        final order = switch (sort) {
          'newest' => ((b['created_at'] as int?) ?? 0).compareTo(
            (a['created_at'] as int?) ?? 0,
          ),
          'position' => ((a['position'] as int?) ?? 0).compareTo(
            (b['position'] as int?) ?? 0,
          ),
          _ => 0,
        };
        if (order != 0) return order;
        final title = byText(a['title'], b['title']);
        return title != 0 ? title : byText(a['id'], b['id']);
      });
      if (matches.isEmpty &&
          (kind != 'all' ||
              typeFilter.isNotEmpty ||
              tagFilter.isNotEmpty ||
              !match([label, scope]))) {
        continue;
      }
      final show = filtered
          ? !collapsedMatches.contains(id)
          : expanded.contains(id);
      entries.add(
        ListTile(
          leading: Icon(show ? Icons.folder_open : Icons.folder_outlined),
          title: Text(label),
          subtitle: Text('$scope · ${matches.length}'),
          onTap: () => setState(() {
            final toggles = filtered ? collapsedMatches : expanded;
            if (!toggles.remove(id)) toggles.add(id);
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
                    menu(f, true, '$label · $scope'),
                  ],
                )
              : Icon(show ? Icons.expand_less : Icons.expand_more),
        ),
      );
      if (show) {
        for (final i in matches) {
          final file = i['file'] as Json?;
          entries.add(
            Padding(
              padding: const EdgeInsets.only(left: 14),
              child: ListTile(
                leading: Icon(
                  file == null ? Icons.link : Icons.description_outlined,
                ),
                title: Text(i['title']),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      [
                        i['type'],
                        if ((i['description'] as String).isNotEmpty)
                          i['description'],
                        if (file != null)
                          '${file['name']} · ${fileSize(file['size'])}',
                      ].join(' · '),
                    ),
                    if ((i['tags'] as List).isNotEmpty)
                      Wrap(
                        spacing: 4,
                        children: [
                          for (final tag in i['tags'])
                            ActionChip(
                              label: Text('#$tag'),
                              onPressed: () =>
                                  changeFilters(() => tagFilter = fold(tag)),
                            ),
                        ],
                      ),
                  ],
                ),
                onTap: () => open(data, itemId: i['id'] as String?),
                trailing: canManage
                    ? menu(i, false, '${i['title']}\n$label · $scope')
                    : null,
              ),
            ),
          );
        }
      }
    }
    if (kind != 'link' &&
        scopeFilter.isEmpty &&
        typeFilter.isEmpty &&
        tagFilter.isEmpty) {
      for (final f in data.files.where((f) => match([f['name']]))) {
        entries.add(
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: Text(f['name']),
            subtitle: Text(fileSize(f['size'])),
            onTap: () => open(data, legacyFileId: f['id'] as String?),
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
              tooltip: 'Добавить материал',
              onPressed: catalog!.folders.isEmpty
                  ? null
                  : () => edit(folder: false),
              icon: const Icon(Icons.note_add_outlined),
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
                controller: search,
                decoration: const InputDecoration(
                  hintText: 'Поиск по ресурсам',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (v) => changeFilters(() => query = v),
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
                                onSelected: (_) =>
                                    changeFilters(() => kind = k.key),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (filtered || sort != 'position')
                    IconButton(
                      tooltip: 'Сбросить фильтры',
                      onPressed: clearFilters,
                      icon: const Icon(Icons.filter_alt_off_outlined),
                    ),
                  IconButton(
                    tooltip: 'Фильтры',
                    onPressed: catalog == null ? null : advanced,
                    icon: const Icon(Icons.tune),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Сортировка',
                    icon: const Icon(Icons.sort),
                    onSelected: (v) => setState(() => sort = v),
                    itemBuilder: (_) => [
                      for (final e in {
                        'position': 'Заданный порядок',
                        'title': 'По названию',
                        'newest': 'Сначала новые',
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
                  ? Center(
                      child: Text(
                        loading
                            ? 'Загрузка…'
                            : filtered
                            ? 'Ничего не найдено'
                            : 'Нет ресурсов',
                      ),
                    )
                  : ListView(children: entries),
            ),
          ],
        ),
      ),
    );
  }
}
