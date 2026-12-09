use super::App;
use crate::{model::Department, worker::Command, workspace::*};
use anyhow::{Context, Result, ensure};
use native_windows_derive::NwgPartial;
use std::{path::PathBuf, sync::atomic::Ordering};
#[derive(Default, NwgPartial)]
pub(super) struct Desk {
    #[nwg_control(position:(12,10),size:(95,29),text:"Ресурсы")]
    pub resources: nwg::Button,
    #[nwg_control(position:(112,10),size:(100,29),text:"Сотрудники")]
    pub users: nwg::Button,
    #[nwg_control(position:(217,10),size:(85,29),text:"Отделы")]
    pub departments: nwg::Button,
    #[nwg_control(position:(307,10),size:(82,29),text:"Аудит")]
    pub audit: nwg::Button,
    #[nwg_control(position:(395,10),size:(136,29),text:"Создать комнату")]
    pub room: nwg::Button,
    #[nwg_control(position:(537,10),size:(94,29),text:"Обновить")]
    pub refresh: nwg::Button,
    #[nwg_control(position:(12,48),size:(226,27),placeholder_text:Some("Поиск по ресурсам"),limit:256)]
    pub query: nwg::TextInput,
    #[nwg_control(position:(245,48),size:(184,220))]
    pub scope: nwg::ComboBox<String>,
    #[nwg_control(position:(436,48),size:(195,220))]
    pub sort: nwg::ComboBox<String>,
    #[nwg_control(position:(12,84),size:(153,220))]
    pub kind: nwg::ComboBox<String>,
    #[nwg_control(position:(172,84),size:(222,220))]
    pub category: nwg::ComboBox<String>,
    #[nwg_control(position:(401,84),size:(230,220))]
    pub tag: nwg::ComboBox<String>,
    #[nwg_control(position:(12,120),size:(619,155))]
    pub list: nwg::ListBox<String>,
    #[nwg_control(position:(12,283),size:(619,75),readonly:true,flags:"VISIBLE|VSCROLL|TAB_STOP",limit:10000)]
    pub detail: nwg::TextBox,
    #[nwg_control(position:(12,369),size:(116,29),text:"Новая папка")]
    pub create: nwg::Button,
    #[nwg_control(position:(133,369),size:(135,29),text:"Новый материал")]
    pub add_item: nwg::Button,
    #[nwg_control(position:(273,369),size:(105,29),text:"Изменить")]
    pub edit: nwg::Button,
    #[nwg_control(position:(383,369),size:(97,29),text:"Удалить")]
    pub remove: nwg::Button,
    #[nwg_control(position:(485,369),size:(146,29),text:"Открыть")]
    pub action: nwg::Button,
    #[nwg_control(position:(485,369),size:(146,29),text:"Раньше")]
    pub older: nwg::Button,
    #[nwg_control(position:(12,408),size:(619,64))]
    pub notice: nwg::Label,
}
#[derive(Default, NwgPartial)]
pub(super) struct Editor {
    #[nwg_control(position:(12,8),size:(271,20),text:"Название")]
    pub name_label: nwg::Label,
    #[nwg_control(position:(12,30),size:(270,27))]
    pub name: nwg::TextInput,
    #[nwg_control(position:(293,8),size:(255,20),text:"Адрес")]
    pub extra_label: nwg::Label,
    #[nwg_control(position:(293,30),size:(255,27))]
    pub extra: nwg::TextInput,
    #[nwg_control(position:(12,70),size:(270,20),text:"Кому доступно")]
    pub scope_label: nwg::Label,
    #[nwg_control(position:(12,92),size:(270,220))]
    pub scope: nwg::ComboBox<String>,
    #[nwg_control(position:(293,70),size:(255,20),text:"Тип")]
    pub kind_label: nwg::Label,
    #[nwg_control(position:(293,92),size:(255,220))]
    pub kind: nwg::ComboBox<String>,
    #[nwg_control(position:(12,135),size:(530,20),text:"Состав")]
    pub members_label: nwg::Label,
    #[nwg_control(position:(12,159),size:(536,191),flags:"VISIBLE|TAB_STOP|MULTI_SELECT")]
    pub members: nwg::ListBox<String>,
    #[nwg_control(position:(12,135),size:(530,20),text:"Описание")]
    pub desc_label: nwg::Label,
    #[nwg_control(position:(12,158),size:(536,55),flags:"VISIBLE|VSCROLL|TAB_STOP",limit:2000)]
    pub description: nwg::TextBox,
    #[nwg_control(position:(12,223),size:(236,20),text:"Тип материала")]
    pub category_label: nwg::Label,
    #[nwg_control(position:(12,245),size:(236,27),limit:60)]
    pub category: nwg::TextInput,
    #[nwg_control(position:(259,223),size:(289,20),text:"Теги: через запятую или JSON-массив")]
    pub tags_label: nwg::Label,
    #[nwg_control(position:(259,245),size:(289,27),limit:TAG_EDITOR_LIMIT)]
    pub tags: nwg::TextInput,
    #[nwg_control(position:(12,282),size:(119,20),text:"Порядок")]
    pub pos_label: nwg::Label,
    #[nwg_control(position:(12,304),size:(119,27),limit:7)]
    pub pos: nwg::TextInput,
    #[nwg_control(position:(143,282),size:(405,20),text:"Адрес ссылки")]
    pub source_label: nwg::Label,
    #[nwg_control(position:(143,304),size:(405,27),limit:2048)]
    pub source: nwg::TextInput,
    #[nwg_control(position:(143,304),size:(141,29),text:"Выбрать файл…")]
    pub pick: nwg::Button,
    #[nwg_control(position:(290,309),size:(258,47))]
    pub filename: nwg::Label,
    #[nwg_control(position:(12,365),size:(536,64))]
    pub notice: nwg::Label,
    #[nwg_control(position:(302,435),size:(122,29),text:"Сохранить")]
    pub save: nwg::Button,
    #[nwg_control(position:(430,435),size:(118,29),text:"Отмена")]
    pub cancel: nwg::Button,
}
#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum Tab {
    #[default]
    Library,
    Users,
    Departments,
    Audit,
}
#[derive(Default)]
pub(super) struct DeskState {
    active: bool,
    busy: bool,
    writing: Option<u64>,
    loaded: bool,
    tab: Tab,
    roster: Roster,
    lib: Library,
    audit: Vec<Audit>,
    before: Option<i64>,
    rows: Vec<Row>,
    form: Option<Form>,
    scopes: Vec<String>,
    filter_ids: (Option<String>, Option<String>, Option<String>),
    departments: Vec<Department>,
    role: String,
}
struct Form {
    group: Group,
    row: Option<Row>,
    scopes: Vec<String>,
    members: Vec<String>,
    department: Option<DepartmentSnapshot>,
    picked: Option<PathBuf>,
}
fn options(c: &nwg::ComboBox<String>, items: Vec<String>, selected: Option<usize>) {
    c.set_collection(items);
    c.set_selection(selected);
}
fn strings(s: &[&str]) -> Vec<String> {
    s.iter().map(|s| s.to_string()).collect()
}
fn visible(w: bool, handles: &[&nwg::ControlHandle]) {
    for handle in handles {
        if let Some(h) = handle.hwnd() {
            unsafe {
                winapi::um::winuser::ShowWindow(
                    h,
                    if w {
                        winapi::um::winuser::SW_SHOWNA
                    } else {
                        winapi::um::winuser::SW_HIDE
                    },
                );
            }
        }
    }
}
fn scope_name(scope: Option<&str>, deps: &[Department]) -> String {
    scope
        .map(|s| {
            deps.iter()
                .find(|d| d.channel == s)
                .map(|d| d.name.as_str())
                .unwrap_or(s)
        })
        .unwrap_or("Вся организация")
        .into()
}
const ROLES: [&str; 3] = ["member", "moderator", "admin"];
fn role_name(s: &str) -> &str {
    match s {
        "member" => "Сотрудник",
        "moderator" => "Модератор",
        "admin" => "Администратор",
        _ => "Неизвестная роль",
    }
}
fn audit_action(s: &str) -> &str {
    match s {
        "auth.login" => "Вход",
        "auth.login_failed" => "Неудачный вход",
        "auth.logout" => "Выход",
        "user.create" => "Создание аккаунта",
        "user.update" => "Изменение аккаунта",
        "department.create" => "Создание отдела",
        "department.update" => "Изменение отдела",
        "room.create" => "Создание комнаты",
        "file.upload" => "Загрузка файла",
        "file.download" => "Скачивание файла",
        "resource.delete" => "Удаление ресурса",
        "admin.bootstrap" => "Первый администратор",
        _ => s,
    }
}
fn cancel_close(data: &nwg::EventData) {
    if let nwg::EventData::OnWindowClose(c) = data {
        c.close(false)
    }
}
impl App {
    // Owned editors, confirmations and file pickers are part of the same workspace.
    // Never mutate controls or borrow DeskState in a raw activation callback.
    pub(super) fn watch_desk_focus(&self, msg: u32, w: usize, l: isize) {
        use winapi::um::winuser::{GW_OWNER, GetWindow, WM_ACTIVATE, WM_ACTIVATEAPP};
        if !matches!(msg, WM_ACTIVATE | WM_ACTIVATEAPP) || !self.desk_window.visible() {
            return;
        }
        let foreground = if msg == WM_ACTIVATEAPP {
            if w != 0 {
                return;
            } // The activated workspace window handles WM_ACTIVATE.
            false
        } else if w & 0xffff != 0 {
            w >> 16 == 0
        } else {
            let mut other = l as winapi::shared::windef::HWND;
            while !other.is_null() {
                if Some(other) == self.desk_window.handle.hwnd() {
                    return;
                }
                other = unsafe { GetWindow(other, GW_OWNER) };
            }
            false
        };
        let mut focus = self.desk_focus.get();
        if focus.changed(foreground) {
            self.desk_focus.set(focus);
            self.desk_epoch.fetch_add(1, Ordering::AcqRel);
            self.notice.sender().notice();
        }
    }
    pub(super) fn apply_desk_focus(&self) {
        let mut focus = self.desk_focus.get();
        if focus.take_change() {
            self.desk_focus.set(focus);
            self.desk_invalidate();
        }
    }
    pub(super) fn desk_resources_changed(&self) {
        if self.desk_state.borrow().tab == Tab::Library {
            self.desk_invalidate();
        }
    }
    pub(super) fn desk_close_event(&self, data: &nwg::EventData) {
        cancel_close(data);
        self.close_desk()
    }
    pub(super) fn editor_close_event(&self, data: &nwg::EventData) {
        cancel_close(data);
        self.cancel_editor()
    }
    pub(super) fn close_desk(&self) {
        self.desk_epoch.fetch_add(1, Ordering::AcqRel);
        self.cancel_editor();
        self.desk_window.set_visible(false);
        self.desk_focus.set(LibraryFocus::default());
        self.desk_state.replace(DeskState::default());
        self.desk.list.clear();
        self.desk.detail.set_text("");
        self.desk.query.set_text("");
        for c in [
            &self.desk.kind,
            &self.desk.scope,
            &self.desk.sort,
            &self.desk.category,
            &self.desk.tag,
        ] {
            options(c, vec![], None);
        }
        self.desk.notice.set_text("");
    }
    pub(super) fn open_desk(&self) {
        if !self.desk_btn.enabled() {
            return;
        }
        if self.desk_state.borrow().active {
            self.desk_window.set_visible(true);
            self.desk_window.set_focus();
            return;
        }
        let s = self.state.borrow();
        let Some(u) = &s.account else { return };
        let mut d = self.desk_state.borrow_mut();
        d.active = true;
        d.role = u.role.clone();
        d.departments = s.directory.departments.clone().unwrap_or_default();
        drop(d);
        drop(s);
        self.desk_window.set_visible(true);
        self.resources();
    }
    pub(super) fn desk_invalidate(&self) {
        if !self.desk_state.borrow().active {
            return;
        }
        let deps = self
            .state
            .borrow()
            .directory
            .departments
            .clone()
            .unwrap_or_default();
        self.desk_state.borrow_mut().departments = deps;
        // The server can broadcast our own committed mutation before its HTTP response.
        // Clear all privileged rows immediately, but do not replace that pending response
        // with a GET: it is the only confirmation that a room was actually created.
        if self.desk_state.borrow().writing.is_some() {
            self.clear_catalog();
            self.desk
                .notice
                .set_text("Каталог изменился. Ожидаем подтверждения сервера…");
            self.desk_buttons();
        } else {
            self.reload("Каталог обновился. Проверьте данные перед изменением.");
        }
    }
    fn load_work(&self, work: Work) {
        let n = self.desk_epoch.fetch_add(1, Ordering::AcqRel) + 1;
        {
            let mut s = self.desk_state.borrow_mut();
            s.busy = true;
            s.writing = matches!(work, Work::Save(_)).then_some(n);
        }
        self.desk_buttons();
        if !self.queue(Command::Workspace(n, self.desk_epoch.clone(), work)) {
            {
                let mut s = self.desk_state.borrow_mut();
                s.busy = false;
                s.writing = None;
            }
            self.desk.notice.set_text("Нет подключения.");
            self.desk_buttons();
        }
    }
    fn switch_tab(&self, tab: Tab) {
        let mut s = self.desk_state.borrow_mut();
        if !s.active || s.busy || tab != Tab::Library && s.role != "admin" {
            return;
        }
        s.tab = tab;
        drop(s);
        self.reload("");
    }
    pub(super) fn resources(&self) {
        self.switch_tab(Tab::Library)
    }
    pub(super) fn users(&self) {
        self.switch_tab(Tab::Users)
    }
    pub(super) fn departments(&self) {
        self.switch_tab(Tab::Departments)
    }
    pub(super) fn audit(&self) {
        self.switch_tab(Tab::Audit)
    }
    pub(super) fn desk_refresh(&self) {
        self.reload("")
    }
    fn clear_catalog(&self) {
        self.cancel_editor();
        let mut s = self.desk_state.borrow_mut();
        if !s.active {
            return;
        }
        if s.loaded && !s.scopes.is_empty() {
            let chosen = |c: &nwg::ComboBox<String>| {
                c.selection()
                    .filter(|i| *i > 0)
                    .and_then(|_| c.selection_string())
            };
            s.filter_ids = (
                self.desk
                    .scope
                    .selection()
                    .and_then(|i| s.scopes.get(i).cloned()),
                chosen(&self.desk.tag),
                chosen(&self.desk.category),
            );
        }
        s.loaded = false;
        s.roster = Roster::default();
        s.lib = Library::default();
        s.audit.clear();
        s.rows.clear();
        s.before = None;
        s.scopes.clear();
        drop(s);
        self.desk.list.clear();
        self.desk.detail.set_text("");
        for c in [&self.desk.scope, &self.desk.tag, &self.desk.category] {
            options(c, vec![], None);
        }
    }
    fn reload(&self, notice: &str) {
        self.clear_catalog();
        let s = self.desk_state.borrow();
        if !s.active {
            return;
        }
        let work = match s.tab {
            Tab::Library => Work::Library,
            Tab::Audit => Work::Audit(None),
            _ => Work::Roster,
        };
        drop(s);
        if !self.desk_focus.get().ready() {
            self.desk_state.borrow_mut().busy = false;
            self.desk
                .notice
                .set_text("Вернитесь в рабочее пространство, чтобы обновить данные.");
            self.desk_buttons();
            return;
        }
        self.desk.notice.set_text(notice);
        self.load_work(work);
    }
    pub(super) fn audit_older(&self) {
        let s = self.desk_state.borrow();
        if !s.active || s.busy || s.tab != Tab::Audit {
            return;
        }
        let before = s.before;
        drop(s);
        if let Some(cursor) = before {
            self.load_work(Work::Audit(Some(cursor)))
        }
    }
    pub(super) fn desk_reply(&self, epoch: u64, result: Result<Reply, String>) {
        let mut s = self.desk_state.borrow_mut();
        let writing = s.writing == Some(epoch);
        if !s.active
            || !writing
                && (self.desk_epoch.load(Ordering::Acquire) != epoch
                    || !self.desk_focus.get().ready())
        {
            return;
        }
        s.busy = false;
        s.writing = None;
        let mut authorized_link = None;
        match result {
            Ok(Reply::Roster(r)) => {
                s.roster = r;
                s.loaded = true
            }
            Ok(Reply::Library(l)) => {
                s.lib = l;
                s.loaded = true
            }
            Ok(Reply::AuthorizedLink(l, url)) => {
                s.lib = l;
                s.loaded = true;
                authorized_link = Some(url);
            }
            Ok(Reply::Audit(a)) => {
                s.audit.extend(a.entries);
                s.before = a.next;
                s.loaded = true
            }
            Ok(Reply::Downloaded) => {
                drop(s);
                self.desk.notice.set_text("Файл сохранён.");
                self.desk_buttons();
                return;
            }
            Ok(Reply::Saved(group, room)) => {
                drop(s);
                if let Some(t) = room {
                    self.created_room.replace(Some(t));
                    self.queue(Command::RefreshCatalog);
                    self.close_desk();
                    self.status.set_text("Комната создана. Обновляем каталог…");
                } else {
                    self.reload("Изменения сохранены.");
                    if matches!(group, Group::User | Group::Department) {
                        self.queue(Command::RefreshCatalog);
                    }
                }
                return;
            }
            Err(e) => {
                let had_snapshot = s.loaded;
                drop(s);
                if had_snapshot || writing {
                    self.reload(&e)
                } else {
                    self.desk.notice.set_text(&e);
                    self.desk_buttons();
                }
                return;
            }
        }
        if s.tab == Tab::Library && s.loaded {
            let mut scopes = vec!["".to_owned(), "global".into()];
            scopes.extend(s.departments.iter().map(|d| d.channel.clone()));
            let mut names = strings(&["Все области", "Вся организация"]);
            names.extend(s.departments.iter().map(|d| d.name.clone()));
            let idx = s
                .filter_ids
                .0
                .as_ref()
                .and_then(|old| scopes.iter().position(|v| v == old))
                .unwrap_or(0);
            s.scopes = scopes;
            options(&self.desk.scope, names, Some(idx));
            let select = |c: &nwg::ComboBox<String>, values: Vec<String>| {
                let old = c.selection_string();
                let i = old
                    .and_then(|v| values.iter().position(|x| *x == v))
                    .unwrap_or(0);
                options(c, values, Some(i));
            };
            select(
                &self.desk.sort,
                strings(&["По порядку", "По названию", "Сначала новые"]),
            );
            select(
                &self.desk.kind,
                strings(&["Все форматы", "Файлы", "Ссылки"]),
            );
            for (c, title, old, mut v) in [
                (
                    &self.desk.tag,
                    "Все теги",
                    &s.filter_ids.1,
                    s.lib
                        .items
                        .iter()
                        .flat_map(|it| it.tags.clone())
                        .collect::<Vec<_>>(),
                ),
                (
                    &self.desk.category,
                    "Все типы",
                    &s.filter_ids.2,
                    s.lib.items.iter().map(|it| it.category.clone()).collect(),
                ),
            ] {
                v.sort();
                v.dedup();
                v.insert(0, title.into());
                let idx = old
                    .as_ref()
                    .and_then(|old| v.iter().skip(1).position(|k| k == old))
                    .map_or(0, |i| i + 1);
                options(c, v, Some(idx));
            }
        }
        drop(s);
        self.desk_filter();
        if let Some(url) = authorized_link
            && self.desk_epoch.load(Ordering::Acquire) == epoch
            && self.desk_focus.get().ready()
            && self.state.borrow().https_verified
            && self.desk_window.visible()
            && self.desk_window.handle.hwnd()
                == Some(unsafe { winapi::um::winuser::GetForegroundWindow() })
            && !self.launch_url(&url)
        {
            self.desk
                .notice
                .set_text("Не удалось открыть ссылку в браузере.");
        }
    }
    pub(super) fn desk_filter(&self) {
        let Ok(mut s) = self.desk_state.try_borrow_mut() else {
            return;
        };
        if !s.active || !s.loaded {
            return;
        }
        let d = &self.desk;
        let selected = |c: &nwg::ComboBox<String>| {
            if c.selection().is_some_and(|i| i > 0) {
                c.selection_string().unwrap_or_default()
            } else {
                String::new()
            }
        };
        let rows = match s.tab {
            Tab::Library => s.lib.rows(&Filters {
                query: d.query.text(),
                scope: d
                    .scope
                    .selection()
                    .and_then(|i| s.scopes.get(i).cloned())
                    .unwrap_or_default(),
                sort: d.sort.selection().unwrap_or(0),
                kind: match d.kind.selection() {
                    Some(1) => "file",
                    Some(2) => "link",
                    _ => "",
                }
                .into(),
                category: selected(&d.category),
                tag: selected(&d.tag),
            }),
            Tab::Users => (0..s.roster.users.len()).map(Row::User).collect(),
            Tab::Departments => (0..s.roster.departments.len())
                .map(Row::Department)
                .collect(),
            Tab::Audit => (0..s.audit.len()).map(Row::Audit).collect(),
        };
        let labels = rows
            .iter()
            .map(|r| match *r {
                Row::Folder(i) => {
                    let f = &s.lib.folders[i];
                    format!(
                        "Папка: {} — {}",
                        f.name,
                        scope_name(f.department.as_deref(), &s.departments)
                    )
                }
                Row::Item(i) => {
                    let it = &s.lib.items[i];
                    format!("    {} · {}", it.title, it.category)
                }
                Row::User(i) => {
                    let u = &s.roster.users[i];
                    format!(
                        "{} · {}{}",
                        u.nickname,
                        role_name(&u.role),
                        if u.active == 0 {
                            " · заблокирован"
                        } else {
                            ""
                        }
                    )
                }
                Row::Department(i) => {
                    let p = &s.roster.departments[i];
                    format!("{} · {}", p.name, p.channel)
                }
                Row::Audit(i) => {
                    let a = &s.audit[i];
                    format!(
                        "{} · {} · {}",
                        a.time,
                        audit_action(&a.action),
                        a.nickname.as_deref().unwrap_or("Неавторизован")
                    )
                }
            })
            .collect();
        s.rows = rows;
        let initial = (s.tab != Tab::Library && !s.rows.is_empty()).then_some(0);
        drop(s);
        d.list.set_collection(labels);
        d.list.set_selection(initial);
        self.desk_selection();
    }
    fn row(&self) -> Option<Row> {
        let s = self.desk_state.try_borrow().ok()?;
        if !s.loaded || s.busy || !self.desk_focus.get().ready() {
            return None;
        }
        self.desk
            .list
            .selection()
            .and_then(|i| s.rows.get(i).copied())
    }
    pub(super) fn desk_selection(&self) {
        let r = self.row();
        let Ok(s) = self.desk_state.try_borrow() else {
            return;
        };
        let detail = match r {
            Some(Row::Item(i)) => {
                let it = &s.lib.items[i];
                format!(
                    "{}\r\n{}\r\n{} · {}",
                    it.title,
                    it.description,
                    it.editor_tags(),
                    it.file
                        .as_ref()
                        .map(|f| f.name.as_str())
                        .or(it.url.as_deref())
                        .unwrap_or("Источник недоступен")
                )
            }
            Some(Row::User(i)) => s.roster.users[i].departments.join(", "),
            Some(Row::Department(i)) => s
                .roster
                .users
                .iter()
                .filter(|u| u.departments.contains(&s.roster.departments[i].channel))
                .map(|u| u.nickname.as_str())
                .collect::<Vec<_>>()
                .join(", "),
            Some(Row::Audit(i)) => {
                let a = &s.audit[i];
                format!(
                    "{} · {} · {}\r\n{}",
                    a.time,
                    audit_action(&a.action),
                    a.ip,
                    a.subject.as_deref().unwrap_or("")
                )
            }
            Some(Row::Folder(i)) => format!(
                "Кому доступны материалы: {}",
                scope_name(s.lib.folders[i].department.as_deref(), &s.departments)
            ),
            None if s.rows.is_empty() => "Нет записей".into(),
            None => "Выберите запись.".into(),
        };
        drop(s);
        self.desk.detail.set_text(&detail);
        self.desk_buttons()
    }
    fn desk_buttons(&self) {
        let r = self.row();
        let s = self.desk_state.borrow();
        let d = &self.desk;
        let ready = s.loaded && !s.busy && self.desk_focus.get().ready();
        let lib = s.tab == Tab::Library;
        let admin = s.role == "admin";
        let can = Group::Item.writable(&s.role);
        for b in [&d.users, &d.departments, &d.audit] {
            b.set_visible(admin);
            b.set_enabled(!s.busy)
        }
        d.room.set_visible(can);
        d.room.set_enabled(!s.busy);
        d.resources.set_enabled(!s.busy);
        d.refresh.set_enabled(!s.busy);
        visible(
            lib,
            &[
                &d.query.handle,
                &d.scope.handle,
                &d.kind.handle,
                &d.category.handle,
                &d.tag.handle,
                &d.sort.handle,
            ],
        );
        let manage = match s.tab {
            Tab::Library => can,
            Tab::Audit => false,
            _ => admin,
        };
        d.create.set_visible(manage);
        d.create.set_enabled(ready);
        d.create.set_text(match s.tab {
            Tab::Users => "Новый аккаунт",
            Tab::Departments => "Новый отдел",
            _ => "Новая папка",
        });
        d.edit.set_visible(manage);
        d.edit.set_enabled(ready && r.is_some());
        d.add_item.set_visible(lib && can);
        d.add_item.set_enabled(ready && !s.lib.folders.is_empty());
        d.remove.set_visible(lib && can);
        d.remove.set_enabled(ready && r.is_some());
        d.action.set_visible(lib);
        let item = match r {
            Some(Row::Item(i)) => s.lib.items.get(i),
            _ => None,
        };
        d.action.set_enabled(
            ready
                && item.is_some_and(|it| {
                    it.file.is_some() || it.url.as_deref().is_some_and(|url| link(url).is_ok())
                }),
        );
        d.action
            .set_text(if item.is_some_and(|it| it.file.is_some()) {
                "Скачать файл…"
            } else {
                "Открыть ссылку ↗"
            });
        d.older.set_visible(s.tab == Tab::Audit);
        d.older.set_enabled(ready && s.before.is_some());
        d.list.set_enabled(ready);
    }

    pub(super) fn cancel_editor(&self) {
        self.desk_window.set_enabled(true);
        self.edit_window.set_visible(false);
        self.desk_state.borrow_mut().form = None;
        let e = &self.editor;
        for c in [&e.name, &e.extra, &e.pos, &e.source, &e.tags, &e.category] {
            c.set_text("");
        }
        e.extra.set_password_char(None);
        e.description.set_text("");
        e.filename.set_text("");
        e.notice.set_text("");
        e.members.clear();
        options(&e.scope, vec![], None);
        options(&e.kind, vec![], None);
    }
    pub(super) fn new_room(&self) {
        self.form(Group::Room, None)
    }
    pub(super) fn new_item(&self) {
        self.form(Group::Item, None)
    }
    pub(super) fn desk_create(&self) {
        let tab = self.desk_state.borrow().tab;
        let group = match tab {
            Tab::Library => Group::Folder,
            Tab::Users => Group::User,
            Tab::Departments => Group::Department,
            Tab::Audit => return,
        };
        self.form(group, None)
    }
    pub(super) fn desk_edit(&self) {
        let Some(r) = self.row() else { return };
        let g = match r {
            Row::User(_) => Group::User,
            Row::Department(_) => Group::Department,
            Row::Item(_) => Group::Item,
            Row::Folder(_) => Group::Folder,
            _ => return,
        };
        self.form(g, Some(r))
    }
    fn form(&self, group: Group, row: Option<Row>) {
        let mut s = self.desk_state.borrow_mut();
        if !s.active || s.busy || !group.writable(&s.role) || !s.loaded && group != Group::Room {
            return;
        }
        let e = &self.editor;
        let mut form = Form {
            group,
            row,
            scopes: vec![],
            members: vec![],
            department: None,
            picked: None,
        };
        let user = if let Some(Row::User(i)) = row {
            s.roster.users.get(i)
        } else {
            None
        };
        let dept = if let Some(Row::Department(i)) = row {
            s.roster.departments.get(i)
        } else {
            None
        };
        let folder = if let Some(Row::Folder(i)) = row {
            s.lib.folders.get(i)
        } else {
            None
        };
        let item = if let Some(Row::Item(i)) = row {
            s.lib.items.get(i)
        } else {
            None
        };
        let is_item = group == Group::Item;
        let is_user = group == Group::User;
        let is_dept = group == Group::Department;
        let is_room = group == Group::Room;
        let is_folder = group == Group::Folder;
        e.name_label.set_text(if is_user {
            "Ник"
        } else {
            "Название"
        });
        e.name.set_enabled(!is_user || user.is_none());
        e.name.set_text(
            user.map(|u| u.nickname.as_str())
                .or(dept.map(|d| d.name.as_str()))
                .or(folder.map(|f| f.name.as_str()))
                .or(item.map(|i| i.title.as_str()))
                .unwrap_or(""),
        );
        visible(
            is_room || is_dept || is_user,
            &[&e.extra_label.handle, &e.extra.handle],
        );
        e.extra_label.set_text(if is_user {
            if user.is_some() {
                "Новый пароль (необязательно)"
            } else {
                "Пароль (12–128 символов)"
            }
        } else {
            "Адрес: например, #project"
        });
        e.extra.set_password_char(is_user.then_some('●'));
        e.extra.set_enabled(!is_dept || dept.is_none());
        e.extra
            .set_text(dept.map(|d| d.channel.as_str()).unwrap_or(""));
        visible(
            !is_dept && (!is_user || user.is_some()),
            &[&e.scope.handle, &e.scope_label.handle],
        );
        e.scope_label.set_text(if is_user {
            "Доступ к аккаунту"
        } else if is_item {
            "Папка и её аудитория"
        } else {
            "Кому доступно"
        });
        if is_folder || is_room {
            form.scopes.push("global".into());
            form.scopes
                .extend(s.departments.iter().map(|d| d.channel.clone()));
            let mut names = vec!["Вся организация".into()];
            names.extend(
                s.departments
                    .iter()
                    .map(|d| format!("{} · {}", d.name, d.channel)),
            );
            let idx = folder.and_then(|f| {
                form.scopes
                    .iter()
                    .position(|k| k == f.department.as_deref().unwrap_or("global"))
            });
            options(&e.scope, names, idx);
        } else if is_item {
            form.scopes = s.lib.folders.iter().map(|f| f.id.clone()).collect();
            options(
                &e.scope,
                s.lib
                    .folders
                    .iter()
                    .map(|f| f.destination_label(&s.departments))
                    .collect(),
                s.lib.initial_item_destination(item),
            );
        } else if let Some(u) = user {
            options(
                &e.scope,
                strings(&["Активен", "Заблокирован"]),
                Some(usize::from(u.active == 0)),
            );
        }
        visible(
            is_room || is_item || is_user,
            &[&e.kind_label.handle, &e.kind.handle],
        );
        e.kind_label.set_text(if is_user {
            "Роль"
        } else if is_room {
            "Тип комнаты"
        } else {
            "Формат материала"
        });
        if is_user {
            options(
                &e.kind,
                ROLES.iter().map(|r| role_name(r).into()).collect(),
                user.map_or(Some(0), |u| ROLES.iter().position(|r| *r == u.role)),
            );
        } else if is_item {
            options(
                &e.kind,
                strings(&["Ссылка", "Файл"]),
                Some(usize::from(item.is_some_and(|it| it.file.is_some()))),
            );
        } else if is_room {
            options(&e.kind, strings(&["Чат", "Канал"]), Some(0));
        }
        visible(
            is_user || is_dept,
            &[&e.members_label.handle, &e.members.handle],
        );
        if is_user || is_dept {
            let (labels, selected) = if is_user {
                form.members = s
                    .roster
                    .departments
                    .iter()
                    .map(|d| d.channel.clone())
                    .collect();
                (
                    s.roster
                        .departments
                        .iter()
                        .map(|d| format!("{} · {}", d.name, d.channel))
                        .collect(),
                    user.map(|u| u.departments.clone()).unwrap_or_default(),
                )
            } else {
                form.members = s.roster.users.iter().map(|u| u.id.clone()).collect();
                form.department = dept.map(|d| s.roster.snapshot(d));
                (
                    s.roster
                        .users
                        .iter()
                        .map(|u| {
                            format!(
                                "{}{}",
                                u.nickname,
                                if u.active == 0 {
                                    " · заблокирован"
                                } else {
                                    ""
                                }
                            )
                        })
                        .collect(),
                    form.department
                        .as_ref()
                        .map(|d| d.members.clone())
                        .unwrap_or_default(),
                )
            };
            e.members_label.set_text(if is_user {
                "Отделы сотрудника · щелчок меняет выбор"
            } else {
                "Сотрудники отдела · щелчок меняет выбор"
            });
            e.members.set_collection(labels);
            for (i, id) in form.members.iter().enumerate() {
                if selected.contains(id) {
                    e.members.multi_add_selection(i);
                }
            }
        }
        visible(is_folder || is_item, &[&e.pos.handle, &e.pos_label.handle]);
        e.pos.set_text(
            &folder
                .map(|f| f.position)
                .or(item.map(|it| it.position))
                .unwrap_or(0)
                .to_string(),
        );
        visible(
            is_item,
            &[
                &e.desc_label.handle,
                &e.description.handle,
                &e.category_label.handle,
                &e.category.handle,
                &e.tags_label.handle,
                &e.tags.handle,
            ],
        );
        e.description
            .set_text(item.map(|it| it.description.as_str()).unwrap_or(""));
        e.category
            .set_text(item.map(|it| it.category.as_str()).unwrap_or(""));
        e.tags
            .set_text(&item.map(Item::editor_tags).unwrap_or_default());
        e.source
            .set_text(item.and_then(|it| it.url.as_deref()).unwrap_or(""));
        e.filename.set_text(
            item.and_then(|it| it.file.as_ref())
                .map(|f| f.name.as_str())
                .unwrap_or("Файл не выбран"),
        );
        let title = match (group, row.is_some()) {
            (Group::Room, _) => "Новая комната",
            (Group::Department, false) => "Новый отдел",
            (Group::Department, true) => "Изменить отдел",
            (Group::User, false) => "Новый аккаунт",
            (Group::User, true) => "Изменить аккаунт",
            (Group::Item, false) => "Новый материал",
            (Group::Item, true) => "Изменить материал",
            (Group::Folder, false) => "Новая папка",
            (Group::Folder, true) => "Изменить папку",
        };
        s.form = Some(form);
        drop(s);
        self.source_changed();
        e.notice.set_text("");
        self.edit_window.set_text(title);
        // Activate the owned editor before disabling its parent: the intermediate
        // focus must not jump to chat and invalidate the form we just populated.
        self.edit_window.set_visible(true);
        self.desk_window.set_enabled(false);
        e.name.set_focus();
    }
    pub(super) fn source_changed(&self) {
        let Ok(s) = self.desk_state.try_borrow() else {
            return;
        };
        let is_item = s.form.as_ref().is_some_and(|f| f.group == Group::Item);
        let e = &self.editor;
        let file = e.kind.selection() == Some(1);
        visible(is_item, &[&e.source_label.handle]);
        e.source_label.set_text(if file {
            "Документ до 10 МиБ"
        } else {
            "Адрес ссылки http:// или https://"
        });
        visible(is_item && !file, &[&e.source.handle]);
        visible(is_item && file, &[&e.pick.handle, &e.filename.handle]);
    }
    pub(super) fn pick_document(&self) {
        let epoch = self.desk_epoch.load(Ordering::Acquire);
        let Some(path) = self.file(
            &self.edit_window,
            nwg::FileDialogAction::Open,
            "Выберите документ до 10 МиБ",
        ) else {
            return;
        };
        if self.desk_epoch.load(Ordering::Acquire) != epoch {
            return;
        }
        let mut s = self.desk_state.borrow_mut();
        let Some(f) = s.form.as_mut().filter(|f| f.group == Group::Item) else {
            return;
        };
        let name = path.file_name().unwrap_or_default().to_string_lossy();
        self.editor.filename.set_text(&name);
        if self.editor.name.text().trim().is_empty() {
            self.editor.name.set_text(&name);
        }
        f.picked = Some(path);
    }
    fn mutation(&self) -> Result<(Mutation, Option<String>)> {
        let s = self.desk_state.borrow();
        let f = s.form.as_ref().context("Откройте форму заново.")?;
        let e = &self.editor;
        ensure!(
            s.active && !s.busy && f.group.writable(&s.role),
            "Нет доступа к редактору."
        );
        let scope = e
            .scope
            .selection()
            .and_then(|i| f.scopes.get(i))
            .map(String::as_str);
        let mut confirm = None;
        let selected = || -> Result<Vec<String>> {
            e.members
                .multi_selection()
                .iter()
                .map(|i| f.members.get(*i).cloned().context("Состав изменился."))
                .collect()
        };
        let name = e.name.text();
        let m = match f.group {
            Group::Room => room(
                &name,
                &e.extra.text(),
                match e.kind.selection() {
                    Some(0) => "chat",
                    Some(1) => "channel",
                    _ => "",
                },
                scope,
                &s.departments,
            )?,
            Group::User => {
                let old = match f.row {
                    Some(Row::User(i)) => Some(&s.roster.users[i]),
                    _ => None,
                };
                ensure!(
                    old.is_none_or(|u| u.departments.iter().all(|d| f.members.contains(d))),
                    "Список отделов неполон. Обновите каталог."
                );
                ensure!(
                    old.is_none() || e.scope.selection().is_some(),
                    "Выберите состояние аккаунта."
                );
                account(
                    old,
                    &name,
                    &e.extra.text(),
                    e.kind
                        .selection()
                        .and_then(|i| ROLES.get(i))
                        .copied()
                        .unwrap_or(""),
                    e.scope.selection() == Some(0),
                    selected()?,
                )?
            }
            Group::Department => {
                department(f.department.as_ref(), &name, &e.extra.text(), selected()?)?
            }
            Group::Folder => {
                let old = match f.row {
                    Some(Row::Folder(i)) => Some(&s.lib.folders[i]),
                    _ => None,
                };
                let new = audience(scope, &s.departments)?;
                confirm = old.and_then(|folder| folder.access_change_question(new, &s.departments));
                folder(old, &name, &e.pos.text(), scope, &s.departments)?
            }
            Group::Item => {
                let old = match f.row {
                    Some(Row::Item(i)) => Some(&s.lib.items[i]),
                    _ => None,
                };
                let dest = s
                    .lib
                    .folders
                    .iter()
                    .find(|p| Some(p.id.as_str()) == scope)
                    .context("Выберите папку назначения.")?;
                let from = old
                    .map(|it| {
                        s.lib
                            .folders
                            .iter()
                            .find(|p| p.id == it.folder)
                            .context("Исходная папка недоступна.")
                    })
                    .transpose()?;
                let source = if e.kind.selection() == Some(0) {
                    Source::Link(e.source.text())
                } else if let Some(p) = &f.picked {
                    Source::Upload(p.clone())
                } else {
                    Source::Keep
                };
                confirm = dest.publication_question(from, &source, &s.departments);
                item(
                    old,
                    dest,
                    &ItemFields {
                        title: &name,
                        description: &e.description.text(),
                        category: &e.category.text(),
                        tags: &e.tags.text(),
                        position: &e.pos.text(),
                    },
                    source,
                )?
            }
        };
        Ok((m, confirm))
    }
    fn confirm(&self, parent: &nwg::Window, message: &str) -> bool {
        nwg::modal_message(
            parent,
            &nwg::MessageParams {
                title: "Подтверждение",
                content: message,
                buttons: nwg::MessageButtons::YesNo,
                icons: nwg::MessageIcons::Warning,
            },
        ) == nwg::MessageChoice::Yes
    }
    pub(super) fn desk_save(&self) {
        let epoch = self.desk_epoch.load(Ordering::Acquire);
        match self.mutation() {
            Err(e) => self.editor.notice.set_text(&e.to_string()),
            Ok((m, question)) => {
                if question.is_some_and(|q| !self.confirm(&self.edit_window, &q))
                    || epoch != self.desk_epoch.load(Ordering::Acquire)
                {
                    return;
                }
                self.cancel_editor();
                self.desk.notice.set_text("Сохраняем изменения…");
                self.load_work(Work::Save(m));
            }
        }
    }
    pub(super) fn desk_delete(&self) {
        let epoch = self.desk_epoch.load(Ordering::Acquire);
        let Some(r) = self.row() else { return };
        let (m, name) = {
            let s = self.desk_state.borrow();
            if !Group::Item.writable(&s.role) {
                return;
            }
            match r {
                Row::Item(i) => {
                    let it = &s.lib.items[i];
                    (remove(Group::Item, &it.id, it.revision), it.title.clone())
                }
                Row::Folder(i) => {
                    let f = &s.lib.folders[i];
                    (remove(Group::Folder, &f.id, f.revision), f.name.clone())
                }
                _ => return,
            }
        };
        match m {
            Err(e) => self.desk.notice.set_text(&e.to_string()),
            Ok(m)
                if self.confirm(&self.desk_window, &format!("Удалить «{name}»?"))
                    && epoch == self.desk_epoch.load(Ordering::Acquire) =>
            {
                self.load_work(Work::Save(m))
            }
            Ok(_) => {}
        }
    }
    pub(super) fn desk_action(&self) {
        let epoch = self.desk_epoch.load(Ordering::Acquire);
        let Some(Row::Item(i)) = self.row() else {
            return;
        };
        let it = self.desk_state.borrow().lib.items[i].clone();
        if let Some(file) = it.file {
            if let Some(path) = self.file(
                &self.desk_window,
                nwg::FileDialogAction::Save,
                &format!("Сохранить {}", file.name),
            ) && epoch == self.desk_epoch.load(Ordering::Acquire)
            {
                self.load_work(Work::Download(file.id, path));
            }
        } else if let Ok(selected) = SelectedLink::from_item(&it)
            && self.confirm(
                &self.desk_window,
                &format!(
                    "Открыть ссылку во внешнем браузере?\r\n{}",
                    it.url.as_deref().unwrap_or_default()
                ),
            )
            && epoch == self.desk_epoch.load(Ordering::Acquire)
        {
            self.load_work(Work::OpenLink(selected));
        }
    }
}
