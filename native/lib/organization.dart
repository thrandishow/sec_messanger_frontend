import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'chat.dart';
import 'design.dart';
import 'workspace.dart';

export 'resources.dart';

const roleNames = {
  'member': 'Сотрудник',
  'moderator': 'Модератор',
  'admin': 'Администратор',
};

const auditActions = {
  'auth.login': 'Вход',
  'auth.login_failed': 'Неудачный вход',
  'auth.logout': 'Выход',
  'user.create': 'Создание аккаунта',
  'user.update': 'Изменение аккаунта',
  'file.upload': 'Загрузка файла',
  'file.download': 'Скачивание файла',
  'resource.delete': 'Удаление ресурса',
  'department.create': 'Создание отдела',
  'department.update': 'Изменение отдела',
  'room.create': 'Создание комнаты',
  'admin.bootstrap': 'Первый администратор',
};

class Organization extends StatefulWidget {
  final Chat chat;
  const Organization({super.key, required this.chat});
  @override
  State<Organization> createState() => _OrganizationState();
}

class _OrganizationState extends State<Organization> {
  List<Json> users = [], departments = [], audit = [];
  int? before;
  bool busy = false;
  String? error, notice;
  int tab = 0;
  Map<String, String> get departmentNames => {
    for (final d in departments) d['channel'] as String: d['name'] as String,
  };
  ChatApi get api => widget.chat.api;
  Future<void> run(Future<void> Function() task) async {
    if (busy || !widget.chat.admin) return;
    setState(() {
      busy = true;
      error = null;
      notice = null;
    });
    try {
      await task();
    } catch (e) {
      error = errorMessage(e);
      if (e is ClientError && e.status == 409 && e.code == 'STALE_MEMBERSHIP') {
        // Never replay the full replacement against a changed roster.
        users = [];
        departments = [];
        try {
          await directory();
        } catch (reloadError) {
          error =
              '${errorMessage(reloadError)} Обновите список перед повтором.';
        }
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> directory() async {
    final data = await api.get('/api/admin/users');
    if (!mounted || !widget.chat.admin) return;
    users = (data['users'] as List).cast<Json>();
    departments = (data['departments'] as List).cast<Json>();
  }

  Future<void> entries({bool older = false}) async {
    final page = await api.get('/api/admin/audit', {
      if (older) 'before': '$before',
    });
    if (!mounted || !widget.chat.admin) return;
    audit = [if (older) ...audit, ...(page['entries'] as List).cast<Json>()];
    before = page['nextBefore'];
  }

  @override
  void initState() {
    super.initState();
    widget.chat.addListener(checkAccess);
    unawaited(run(directory));
  }

  void checkAccess() {
    if (!mounted || widget.chat.admin) return;
    setState(() {
      users = [];
      departments = [];
      audit = [];
      before = null;
    });
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      Navigator.of(context).popUntil((r) => r == route || r.isFirst);
    }
  }

  @override
  void dispose() {
    widget.chat.removeListener(checkAccess);
    super.dispose();
  }

  Future<void> edit([Json? user]) async {
    final result = await showDialog<Json>(
      context: context,
      builder: (_) => AccountDialog(user: user, departments: departments),
    );
    if (result == null || !mounted) return;
    await run(() async {
      await api.post(
        user == null
            ? '/api/admin/users'
            : "/api/admin/users/${Uri.encodeComponent(user['id'])}",
        result,
      );
      await directory();
      await widget.chat.refreshDirectory();
      notice = 'Аккаунт сохранён. Изменённый пользователь должен войти заново.';
    });
  }

  Future<void> editDepartment([Json? department]) async {
    final oldAddress = department?['channel'] as String?;
    final originalName = department?['name'] as String? ?? '';
    var name = originalName, channel = oldAddress ?? '';
    final members = {
      for (final u in users)
        if (memberships(u).contains(oldAddress)) u['id'] as String,
    };
    final originalMembers = members.toList()..sort();
    bool membersChanged() =>
        members.length != originalMembers.length ||
        !members.containsAll(originalMembers);
    bool hasChanges() =>
        oldAddress == null || name.trim() != originalName || membersChanged();
    final form = GlobalKey<FormState>();
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
          title: Text(oldAddress == null ? 'Новый отдел' : 'Изменить отдел'),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: Form(
                key: form,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextFormField(
                      initialValue: originalName,
                      decoration: const InputDecoration(labelText: 'Название'),
                      maxLength: 80,
                      onChanged: (v) => set(() => name = v),
                      validator: (v) => v == null || v.trim().isEmpty
                          ? 'Введите название'
                          : null,
                    ),
                    if (oldAddress == null)
                      TextFormField(
                        initialValue: channel,
                        decoration: const InputDecoration(
                          labelText: 'Адрес отдела',
                          hintText: '#finance',
                        ),
                        onChanged: (v) => channel = v,
                        validator: (v) => roomAddress.hasMatch(v ?? '')
                            ? null
                            : 'Проверьте адрес отдела',
                      ),
                    const ListTile(title: Text('Сотрудники отдела')),
                    for (final u in users)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(u['nickname']),
                        value: members.contains(u['id']),
                        onChanged: (v) => set(() {
                          if (v == true) {
                            members.add(u['id']);
                          } else {
                            members.remove(u['id']);
                          }
                        }),
                      ),
                  ],
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: hasChanges()
                  ? () {
                      if (form.currentState!.validate()) Navigator.pop(c, true);
                    }
                  : null,
              child: const Text('Сохранить'),
            ),
          ],
        ),
      ),
    );
    if (yes != true || !mounted) return;
    await run(() async {
      await api.post(
        oldAddress == null
            ? '/api/admin/departments'
            : '/api/admin/departments/${Uri.encodeComponent(oldAddress)}',
        {
          if (oldAddress == null) 'channel': channel,
          if (oldAddress == null || name.trim() != originalName)
            'name': name.trim(),
          if (oldAddress == null || membersChanged())
            'members': members.toList()..sort(),
          if (oldAddress != null && membersChanged())
            'expectedMembers': originalMembers,
        },
      );
      await directory();
      await widget.chat.refreshDirectory();
    });
  }

  @override
  Widget build(BuildContext context) => !widget.chat.admin
      ? const Scaffold(body: Center(child: Text('Управление недоступно.')))
      : Scaffold(
          appBar: AppBar(
            title: const Text('Организация'),
            actions: [
              IconButton(
                tooltip: 'Обновить',
                onPressed: busy
                    ? null
                    : () => run(tab == 2 ? entries : directory),
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          bottomNavigationBar: NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: busy
                ? null
                : (i) {
                    setState(() => tab = i);
                    if (i == 2) unawaited(run(entries));
                  },
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.people_outline),
                label: 'Сотрудники',
              ),
              NavigationDestination(
                icon: Icon(Icons.work_outline),
                label: 'Отделы',
              ),
              NavigationDestination(
                icon: Icon(Icons.receipt_long_outlined),
                label: 'Аудит',
              ),
            ],
          ),
          body: Column(
            children: [
              if (busy) const LinearProgressIndicator(),
              if (error != null) ListTile(title: Text(error!)),
              if (notice != null) ListTile(title: Text(notice!)),
              Expanded(
                child: ListView(
                  children: [
                    if (tab == 0) ...[
                      ListTile(
                        leading: const Icon(Icons.person_add_alt),
                        title: const Text('Создать аккаунт'),
                        onTap: busy ? null : () => edit(),
                      ),
                      for (final u in users)
                        ListTile(
                          leading: Avatar(u['nickname']),
                          title: Text(u['nickname']),
                          subtitle: Text(
                            "${roleNames[u['role']]} · ${memberships(u).isEmpty ? 'Без отдела' : memberships(u).map((id) => departmentNames[id] ?? id).join(', ')}${u['active'] == 0 ? ' · Заблокирован' : ''}",
                          ),
                          trailing: const Icon(Icons.edit_outlined),
                          onTap: busy ? null : () => edit(u),
                        ),
                    ],
                    if (tab == 1) ...[
                      ListTile(
                        leading: const Icon(Icons.add),
                        title: const Text('Создать отдел'),
                        onTap: busy ? null : () => editDepartment(),
                      ),
                      for (final d in departments)
                        ListTile(
                          leading: Avatar(d['name'], group: true),
                          title: Text(d['name']),
                          subtitle: Text(d['channel']),
                          trailing: const Icon(Icons.edit_outlined),
                          onTap: busy ? null : () => editDepartment(d),
                        ),
                    ],
                    if (tab == 2) ...[
                      const ListTile(
                        title: Text(
                          'Входы, операции с аккаунтами и документами. Пароли и тексты сообщений сюда не записываются.',
                        ),
                      ),
                      if (!busy && error == null && audit.isEmpty)
                        const ListTile(title: Text('Журнал пока пуст.')),
                      for (final entry in audit)
                        ListTile(
                          title: Text(
                            auditActions[entry['action']] ?? entry['action'],
                          ),
                          subtitle: Text(
                            "${entry['nickname'] ?? 'Неавторизован'} · ${entry['ip']}\n${entry['subject'] ?? ''}",
                          ),
                          trailing: Text(
                            "${dateLabel(entry['time'])}\n${clockLabel(entry['time'])}",
                            textAlign: TextAlign.end,
                          ),
                        ),
                      if (before != null)
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => run(() => entries(older: true)),
                          child: const Text('Более ранние события'),
                        ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
}

class AccountDialog extends StatefulWidget {
  final Json? user;
  final List<Json> departments;
  const AccountDialog({super.key, this.user, required this.departments});
  @override
  State<AccountDialog> createState() => _AccountDialogState();
}

class _AccountDialogState extends State<AccountDialog> {
  String nickname = '', password = '';
  late String role;
  late final String originalRole;
  late final bool originalActive;
  late Set<String> selectedDepartments;
  late final List<String> originalDepartments;
  late bool active;
  final form = GlobalKey<FormState>();
  @override
  void initState() {
    super.initState();
    originalRole = widget.user?['role'] ?? 'member';
    role = originalRole;
    selectedDepartments = memberships(widget.user ?? {});
    originalDepartments = selectedDepartments.toList()..sort();
    originalActive = widget.user?['active'] != 0;
    active = originalActive;
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.user != null;
    final departmentsChanged =
        selectedDepartments.length != originalDepartments.length ||
        !selectedDepartments.containsAll(originalDepartments);
    final changed =
        !editing ||
        departmentsChanged ||
        role != originalRole ||
        active != originalActive ||
        password.isNotEmpty;
    return AlertDialog(
      title: Text(
        editing ? "Изменить @${widget.user!['nickname']}" : 'Создать аккаунт',
      ),
      content: Form(
        key: form,
        child: SizedBox(
          width: 330,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!editing)
                  TextFormField(
                    decoration: const InputDecoration(labelText: 'Ник'),
                    onChanged: (v) => nickname = v,
                    validator: (v) =>
                        RegExp(r'^[A-Za-z][A-Za-z0-9_]{2,23}$')
                            .hasMatch(v ?? '')
                        ? null
                        : '3–24 символа, начните с буквы',
                  ),
                const SizedBox(height: 8),
                TextFormField(
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: editing
                        ? 'Новый пароль (необязательно)'
                        : 'Пароль',
                  ),
                  onChanged: (v) => setState(() => password = v),
                  validator: (v) =>
                      editing && password.isEmpty ||
                          password.length >= 12 && password.length <= 128
                      ? null
                      : 'От 12 до 128 символов',
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: role,
                  decoration: const InputDecoration(labelText: 'Роль'),
                  items: roleNames.entries
                      .map(
                        (e) => DropdownMenuItem(
                          value: e.key,
                          child: Text(e.value),
                        ),
                      )
                      .toList(),
                  onChanged: (v) => setState(() => role = v!),
                ),
                const SizedBox(height: 8),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Отделы'),
                ),
                for (final d in widget.departments)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(d['name']),
                    subtitle: Text(d['channel']),
                    value: selectedDepartments.contains(d['channel']),
                    onChanged: (v) => setState(() {
                      if (v == true) {
                        selectedDepartments.add(d['channel']);
                      } else {
                        selectedDepartments.remove(d['channel']);
                      }
                    }),
                  ),
                if (editing)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Аккаунт активен'),
                    value: active,
                    onChanged: (v) => setState(() => active = v),
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: !changed
              ? null
              : () {
                  if (!form.currentState!.validate()) return;
                  Navigator.pop(context, <String, dynamic>{
                    if (!editing || role != originalRole) 'role': role,
                    if (!editing || departmentsChanged)
                      'departments': selectedDepartments.toList(),
                    if (editing && departmentsChanged)
                      'expectedDepartments': originalDepartments,
                    if (!editing) 'nickname': nickname,
                    if (!editing || password.isNotEmpty) 'password': password,
                    if (editing && active != originalActive) 'active': active,
                  });
                },
          child: const Text('Сохранить'),
        ),
      ],
    );
  }
}
