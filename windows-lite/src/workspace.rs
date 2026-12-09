//! Typed snapshots shared by the Win32 forms and the authenticated HTTP worker.
use crate::model::{Attachment, Department};
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Group {
    Room,
    User,
    Department,
    Folder,
    Item,
}
impl Group {
    pub fn writable(self, role: &str) -> bool {
        match self {
            Self::User | Self::Department => role == "admin",
            _ => matches!(role, "admin" | "moderator"),
        }
    }
    pub fn path(self) -> &'static str {
        match self {
            Self::Room => "api/rooms",
            Self::User => "api/admin/users",
            Self::Department => "api/admin/departments",
            Self::Folder => "api/resources/folders",
            Self::Item => "api/resources/items",
        }
    }
}
pub struct Mutation {
    pub group: Group,
    pub id: Option<String>,
    pub body: Value,
    pub upload: Option<PathBuf>,
    pub delete: bool,
}
impl Mutation {
    fn new(group: Group, id: Option<&str>, body: Value) -> Self {
        Self {
            group,
            id: id.map(str::to_owned),
            body,
            upload: None,
            delete: false,
        }
    }
}
fn field(s: &str, limit: usize) -> Result<&str> {
    let s = s.trim();
    ensure!(
        !s.is_empty() && s.encode_utf16().count() <= limit && !s.chars().any(char::is_control),
        "Проверьте длину и формат поля."
    );
    Ok(s)
}
fn address(s: &str) -> Result<String> {
    let s = s.trim().strip_prefix('#').unwrap_or(s.trim());
    ensure!(
        (1..=48).contains(&s.len())
            && s.bytes().enumerate().all(|(i, b)| b.is_ascii_lowercase()
                || b.is_ascii_digit()
                || i > 0 && matches!(b, b'_' | b'-')),
        "Адрес: до 48 знаков a–z, 0–9, дефис или подчёркивание."
    );
    Ok(format!("#{s}"))
}
pub fn audience<'a>(choice: Option<&'a str>, deps: &[Department]) -> Result<Option<&'a str>> {
    match choice {
        Some("global") => Ok(None),
        Some(s) if deps.iter().any(|d| d.channel == s) => Ok(Some(s)),
        _ => bail!("Выберите, кому будет доступна запись."),
    }
}
pub fn room(
    name: &str,
    slug: &str,
    kind: &str,
    scope: Option<&str>,
    deps: &[Department],
) -> Result<Mutation> {
    ensure!(matches!(kind, "chat" | "channel"), "Выберите тип комнаты.");
    Ok(Mutation::new(
        Group::Room,
        None,
        json!({"name":field(name,80)?,"channel":address(slug)?,"kind":kind,"department":audience(scope,deps)?}),
    ))
}
// IDs are opaque path segments, including whitespace and slash. Never accept dot segments.
pub(crate) fn segment(id: &str) -> Result<String> {
    ensure!(
        !id.is_empty() && !matches!(id, "." | ".."),
        "Неверный идентификатор записи."
    );
    Ok(id
        .bytes()
        .map(|b| {
            if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect())
}
impl Mutation {
    pub fn path(&self) -> Result<String> {
        let mut p = self.group.path().to_owned();
        if let Some(id) = &self.id {
            p.push('/');
            p.push_str(&segment(id)?);
        }
        if self.delete {
            p.push_str("/delete-if-current");
        }
        Ok(p)
    }
}
#[derive(Clone, Debug, Deserialize)]
pub struct Account {
    pub id: String,
    pub nickname: String,
    pub role: String,
    pub active: i32,
    pub departments: Vec<String>,
}
#[derive(Default, Debug, Deserialize)]
pub struct Roster {
    pub users: Vec<Account>,
    pub departments: Vec<Department>,
}
pub struct DepartmentSnapshot {
    pub department: Department,
    pub members: Vec<String>,
}
impl Roster {
    pub fn members(&self, channel: &str) -> Vec<String> {
        self.users
            .iter()
            .filter(|u| u.departments.iter().any(|d| d == channel))
            .map(|u| u.id.clone())
            .collect()
    }
    pub fn snapshot(&self, department: &Department) -> DepartmentSnapshot {
        DepartmentSnapshot {
            department: department.clone(),
            members: self.members(&department.channel),
        }
    }
}
fn same_membership(a: &[String], b: &[String]) -> bool {
    use std::collections::BTreeSet;
    a.iter().collect::<BTreeSet<_>>() == b.iter().collect()
}
pub fn department(
    old: Option<&DepartmentSnapshot>,
    name: &str,
    slug: &str,
    members: Vec<String>,
) -> Result<Mutation> {
    let Some(old) = old else {
        return Ok(Mutation::new(
            Group::Department,
            None,
            json!({"name":field(name,80)?,"channel":address(slug)?,"members":members}),
        ));
    };
    let mut body = json!({});
    if name != old.department.name && name.trim() != old.department.name {
        body["name"] = json!(field(name, 80)?);
    }
    if !same_membership(&members, &old.members) {
        body["members"] = json!(members);
        body["expectedMembers"] = json!(old.members);
    }
    ensure!(body != json!({}), "Нет изменений для сохранения.");
    Ok(Mutation::new(
        Group::Department,
        Some(&old.department.channel),
        body,
    ))
}
pub fn account(
    old: Option<&Account>,
    nick: &str,
    password: &str,
    role: &str,
    active: bool,
    departments: Vec<String>,
) -> Result<Mutation> {
    ensure!(
        matches!(role, "member" | "moderator" | "admin"),
        "Выберите роль."
    );
    let mut body = json!({});
    if let Some(u) = old {
        if role != u.role {
            body["role"] = json!(role);
        }
        if active != (u.active != 0) {
            body["active"] = json!(active);
        }
        // The list box and the server may order the same set differently.
        if !same_membership(&departments, &u.departments) {
            body["departments"] = json!(departments);
            body["expectedDepartments"] = json!(u.departments);
        }
    } else {
        let n = nick.trim();
        ensure!(
            (3..=24).contains(&n.len())
                && n.bytes()
                    .enumerate()
                    .all(|(i, b)| b.is_ascii_alphabetic()
                        || i > 0 && (b.is_ascii_digit() || b == b'_')),
            "Ник: 3–24 латинских буквы, цифры или подчёркивания; начните с буквы."
        );
        body = json!({"nickname":n,"role":role,"departments":departments});
    }
    if old.is_none() || !password.is_empty() {
        ensure!(
            (12..=128).contains(&password.encode_utf16().count()),
            "Пароль должен содержать от 12 до 128 символов."
        );
        body["password"] = json!(password)
    }
    ensure!(body != json!({}), "Нет изменений для сохранения.");
    Ok(Mutation::new(Group::User, old.map(|u| u.id.as_str()), body))
}
#[derive(Debug, Deserialize)]
pub struct AuditPage {
    pub entries: Vec<Audit>,
    #[serde(rename = "nextBefore")]
    pub next: Option<i64>,
}
#[derive(Debug, Deserialize)]
pub struct Audit {
    pub time: String,
    pub action: String,
    pub nickname: Option<String>,
    pub subject: Option<String>,
    pub ip: String,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Folder {
    pub id: String,
    pub revision: Option<i64>,
    pub name: String,
    #[serde(deserialize_with = "Option::<String>::deserialize")]
    pub department: Option<String>,
    pub position: i64,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Item {
    pub id: String,
    pub revision: Option<i64>,
    #[serde(rename = "folderId")]
    pub folder: String,
    pub title: String,
    pub description: String,
    #[serde(rename = "type")]
    pub category: String,
    pub tags: Vec<String>,
    pub position: i64,
    pub created_at: i64,
    pub url: Option<String>,
    pub file: Option<Attachment>,
}
#[derive(Default, Debug, Deserialize)]
pub struct Library {
    pub folders: Vec<Folder>,
    pub items: Vec<Item>,
}
/// A native activation message can arrive inside a modal dialog or while rendering.
/// Invalidate immediately; defer clearing controls and fetching until the notice is handled.
#[derive(Clone, Copy, Default)]
pub struct LibraryFocus {
    background: bool,
    pending: bool,
}
impl LibraryFocus {
    pub fn changed(&mut self, foreground: bool) -> bool {
        if self.background != foreground {
            return false;
        }
        self.background = !foreground;
        self.pending = true;
        true
    }
    pub fn take_change(&mut self) -> bool {
        std::mem::take(&mut self.pending)
    }
    pub fn ready(self) -> bool {
        !self.background && !self.pending
    }
}
// A selection identifies what the user meant; only a new authorized catalog can yield a URL.
pub struct SelectedLink {
    id: String,
    folder: String,
    revision: Option<i64>,
    raw: String,
}
impl SelectedLink {
    pub fn from_item(it: &Item) -> Result<Self> {
        ensure!(it.file.is_none(), "Это не ссылка.");
        let raw = it.url.as_deref().context("Ссылка недоступна.")?;
        link(raw)?;
        Ok(Self {
            id: it.id.clone(),
            folder: it.folder.clone(),
            revision: it.revision,
            raw: raw.into(),
        })
    }

    pub fn authorized_url(&self, fresh: &Library) -> Result<reqwest::Url> {
        let unavailable =
            "Ссылка изменилась или недоступна. Обновите каталог и выберите материал заново.";
        let mut matches = fresh.items.iter().filter(|it| it.id == self.id);
        let it = matches.next().context(unavailable)?;
        ensure!(
            matches.next().is_none()
                && it.file.is_none()
                && it.revision == self.revision
                && it.folder == self.folder
                && fresh.folders.iter().any(|f| f.id == it.folder),
            "{unavailable}"
        );
        let raw = it
            .url
            .as_deref()
            .filter(|s| *s == self.raw)
            .context(unavailable)?;
        link(raw)
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Row {
    Folder(usize),
    Item(usize),
    User(usize),
    Department(usize),
    Audit(usize),
}
#[derive(Default)]
pub struct Filters {
    pub query: String,
    pub scope: String,
    pub kind: String,
    pub category: String,
    pub tag: String,
    pub sort: usize,
}
impl Library {
    // The generic New Material button has no destination, even when a list row is selected.
    pub fn initial_item_destination(&self, edit: Option<&Item>) -> Option<usize> {
        let parent = &edit?.folder;
        self.folders.iter().position(|f| f.id == *parent)
    }
    pub fn rows(&self, f: &Filters) -> Vec<Row> {
        let q = f.query.trim().to_lowercase();
        let has = |s: &str| s.to_lowercase().contains(&q);
        let mut rows = vec![];
        let mut groups = std::collections::HashMap::<&str, Vec<usize>>::new();
        for (i, it) in self.items.iter().enumerate() {
            groups.entry(&it.folder).or_default().push(i)
        }
        let mut folders: Vec<_> = self.folders.iter().enumerate().collect();
        folders.sort_by_cached_key(|(_, p)| (p.position, p.name.to_lowercase(), p.id.clone()));
        for (ix, p) in folders {
            if !f.scope.is_empty() && f.scope != p.department.as_deref().unwrap_or("global") {
                continue;
            }
            let mut items = groups.remove(p.id.as_str()).unwrap_or_default();
            items.retain(|i| {
                let v = &self.items[*i];
                (f.kind.is_empty() || f.kind == if v.file.is_some() { "file" } else { "link" })
                    && (f.category.is_empty()
                        || v.category.to_lowercase() == f.category.to_lowercase())
                    && (f.tag.is_empty()
                        || v.tags
                            .iter()
                            .any(|t| t.to_lowercase() == f.tag.to_lowercase()))
                    && (has(&p.name)
                        || [&v.title, &v.category, &v.description]
                            .iter()
                            .any(|s| has(s))
                        || v.url.as_deref().is_some_and(has)
                        || v.file.as_ref().is_some_and(|x| has(&x.name))
                        || v.tags.iter().any(|s| has(s)))
            });
            items.sort_by_cached_key(|i| {
                let v = &self.items[*i];
                (
                    match f.sort {
                        1 => 0,
                        2 => v.created_at.saturating_neg(),
                        _ => v.position,
                    },
                    v.title.to_lowercase(),
                    v.id.clone(),
                )
            });
            if !items.is_empty()
                || has(&p.name) && f.kind.is_empty() && f.category.is_empty() && f.tag.is_empty()
            {
                rows.push(Row::Folder(ix));
                rows.extend(items.into_iter().map(Row::Item));
            }
        }
        rows
    }
}
fn revision(n: Option<i64>) -> Result<i64> {
    n.filter(|n| (1..=9_007_199_254_740_991).contains(n))
        .context("Не удалось проверить версию записи. Обновите каталог.")
}
fn order(s: &str) -> Result<u32> {
    s.trim()
        .parse::<u32>()
        .ok()
        .filter(|n| *n <= 1_000_000)
        .context("Порядок: целое число от 0 до 1 000 000.")
}
pub fn folder(
    old: Option<&Folder>,
    name: &str,
    pos: &str,
    choice: Option<&str>,
    deps: &[Department],
) -> Result<Mutation> {
    let mut body =
        json!({"name":field(name,120)?,"department":audience(choice,deps)?,"position":order(pos)?});
    if let Some(row) = old {
        body["expectedRevision"] = json!(revision(row.revision)?)
    }
    Ok(Mutation::new(
        Group::Folder,
        old.map(|f| f.id.as_str()),
        body,
    ))
}
pub enum Source {
    Link(String),
    Upload(PathBuf),
    Keep,
}
fn audience_label(scope: Option<&str>, deps: &[Department]) -> String {
    match scope {
        None => "Вся организация".into(),
        Some(channel) => deps.iter().find(|d| d.channel == channel).map_or_else(
            || format!("Отдел {channel}"),
            |d| format!("{} ({channel})", d.name),
        ),
    }
}
impl Folder {
    pub fn destination_label(&self, deps: &[Department]) -> String {
        format!(
            "{} — {}",
            self.name,
            audience_label(self.department.as_deref(), deps)
        )
    }

    pub fn access_change_question(&self, new: Option<&str>, deps: &[Department]) -> Option<String> {
        (self.department.as_deref() != new).then(|| {
            format!(
                "Доступ к папке «{}» и всем её материалам изменится: {}. Продолжить?",
                self.name,
                audience_label(new, deps)
            )
        })
    }

    pub fn publication_question(
        &self,
        from: Option<&Folder>,
        source: &Source,
        deps: &[Department],
    ) -> Option<String> {
        let destination = || self.destination_label(deps);
        if let Source::Upload(path) = source {
            let name = path.file_name().unwrap_or_default().to_string_lossy();
            Some(format!(
                "Загрузить файл «{name}»? Папка и аудитория: {}.",
                destination()
            ))
        } else if from.is_some_and(|f| f.department != self.department) {
            Some(format!(
                "Новая папка и аудитория материала: {}. Продолжить?",
                destination()
            ))
        } else {
            None
        }
    }
}
pub struct ItemFields<'a> {
    pub title: &'a str,
    pub description: &'a str,
    pub category: &'a str,
    pub tags: &'a str,
    pub position: &'a str,
}
// Even a full array of escaped strings fits in the single-line Win32 editor.
pub const TAG_EDITOR_LIMIT: usize = 4096;

fn edited_tags(text: &str) -> Result<Vec<String>> {
    let text = text.trim();
    // Reserve JSON string arrays, not ordinary bracketed tags such as [QA].
    let tags: Vec<String> = if text.strip_prefix('[').is_some_and(|tail| {
        let tail = tail.trim_start();
        tail.starts_with('"') || tail == "]"
    }) {
        serde_json::from_str(text)
            .context("Введите теги через запятую или как JSON-массив строк.")?
    } else {
        let mut tags = Vec::<String>::new();
        for t in text.split(',').map(str::trim).filter(|s| !s.is_empty()) {
            if !tags.iter().any(|x| x.to_lowercase() == t.to_lowercase()) {
                tags.push(t.into());
            }
        }
        tags
    };
    ensure!(tags.len() <= 12, "Можно указать до 12 тегов.");
    for tag in &tags {
        ensure!(
            !tag.trim().is_empty()
                && tag.encode_utf16().count() <= 40
                && !tag.chars().any(char::is_control),
            "Тег должен содержать от 1 до 40 символов без управляющих знаков."
        );
    }
    Ok(tags)
}
impl Item {
    pub fn editor_tags(&self) -> String {
        let plain = self.tags.join(", ");
        if edited_tags(&plain).is_ok_and(|tags| tags == self.tags) {
            plain
        } else {
            // Commas, duplicates, significant whitespace and JSON-looking literals stay distinct.
            serde_json::to_string(&self.tags).expect("an array of strings is serializable")
        }
    }
}
pub fn link(raw: &str) -> Result<reqwest::Url> {
    let value = raw.trim();
    let invalid = || anyhow::anyhow!("Введите адрес http:// или https:// без имени и пароля.");
    let (scheme, tail) = value.split_once("://").ok_or_else(invalid)?;
    let authority = tail.split(['/', '?', '#']).next().unwrap_or("");
    ensure!(
        (scheme.eq_ignore_ascii_case("https") || scheme.eq_ignore_ascii_case("http"))
            && !authority.is_empty()
            && !authority.contains(['@', '%'])
            && !value
                .chars()
                .any(|c| c.is_control() || c.is_whitespace() || c == '\\'),
        "{}",
        invalid()
    );
    let url = reqwest::Url::parse(value).map_err(|_| invalid())?;
    ensure!(
        url.has_host()
            && url.as_str().len() <= 2048
            && url.username().is_empty()
            && url.password().is_none(),
        "{}",
        invalid()
    );
    Ok(url)
}
pub fn item(
    old: Option<&Item>,
    folder: &Folder,
    f: &ItemFields,
    source: Source,
) -> Result<Mutation> {
    let tags = match old {
        Some(stored) if stored.editor_tags() == f.tags => stored.tags.clone(),
        _ => edited_tags(f.tags)?,
    };
    ensure!(
        f.description.encode_utf16().count() <= 2000,
        "Описание до 2000 символов."
    );
    let category = if f.category.trim().is_empty() {
        if matches!(source, Source::Link(_)) {
            "Ссылка"
        } else {
            "Файл"
        }
    } else {
        field(f.category, 60)?
    };
    segment(&folder.id)?;
    let mut body = json!({"folderId":folder.id,"expectedFolderRevision":revision(folder.revision)?,"title":field(f.title,180)?,"type":category,"description":f.description.trim(),"position":order(f.position)?,"tags":tags});
    if let Some(i) = old {
        body["expectedRevision"] = json!(revision(i.revision)?)
    }
    let mut m = Mutation::new(Group::Item, old.map(|r| r.id.as_str()), body);
    match source {
        Source::Link(s) => m.body["url"] = json!(link(&s)?.as_str()),
        Source::Keep => {
            m.body["fileId"] = json!(
                old.and_then(|i| i.file.as_ref())
                    .context("Выберите файл.")?
                    .id
            )
        }
        Source::Upload(p) => m.upload = Some(p),
    }
    Ok(m)
}
pub fn remove(group: Group, id: &str, confirmed_revision: Option<i64>) -> Result<Mutation> {
    ensure!(
        matches!(group, Group::Folder | Group::Item),
        "Нельзя удалить запись."
    );
    segment(id)?;
    let mut m = Mutation::new(
        group,
        Some(id),
        json!({"expectedRevision":revision(confirmed_revision)?}),
    );
    m.delete = true;
    Ok(m)
}
pub fn draft_cleanup(id: &str) -> Result<String> {
    Ok(format!("api/resources/drafts/{}/delete", segment(id)?))
}
pub enum Work {
    Roster,
    Audit(Option<i64>),
    Library,
    OpenLink(SelectedLink),
    Save(Mutation),
    Download(String, PathBuf),
}
#[derive(Debug)]
pub enum Reply {
    Roster(Roster),
    Audit(AuditPage),
    Library(Library),
    AuthorizedLink(Library, reqwest::Url),
    Saved(Group, Option<String>),
    Downloaded,
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn new_material_has_no_default_and_upload_shows_the_chosen_folder_audience() {
        let lib: Library = serde_json::from_value(json!({"folders":[
            {"id":"a","revision":1,"name":"Руководства","department":null,"position":0},
            {"id":"b","revision":3,"name":"Руководства","department":"#ops","position":1}],
            "items":[{"id":"doc","folderId":"b","title":"Отчёт","description":"","type":"Ссылка","tags":[],"position":0,"created_at":0,"url":"https://manual.invalid"}]})).unwrap();
        assert_eq!(lib.initial_item_destination(None), None);
        assert_eq!(lib.initial_item_destination(Some(&lib.items[0])), Some(1));
        let deps = [Department {
            channel: "#ops".into(),
            name: "Смена".into(),
        }];
        let private = &lib.folders[1];
        let global = &lib.folders[0];
        let upload = Source::Upload(std::path::Path::new("private-path").join("отчёт.bin"));
        for from in [None, Some(private), Some(global)] {
            let question = private.publication_question(from, &upload, &deps).unwrap();
            assert!(
                question.contains("Руководства")
                    && question.contains("Смена")
                    && question.contains("#ops")
            );
            assert!(!question.contains("Вся организация"));
            assert!(
                question.contains("отчёт.bin") && !question.contains("private-path"),
                "show the selected filename, not its local path"
            );
        }
        assert!(
            global
                .publication_question(None, &upload, &deps)
                .unwrap()
                .contains("Вся организация")
        );
        assert!(
            private
                .publication_question(None, &upload, &[])
                .unwrap()
                .contains("#ops")
        );
        assert!(
            private
                .publication_question(Some(private), &Source::Keep, &deps)
                .is_none()
        );
        assert!(
            global
                .publication_question(Some(private), &Source::Keep, &deps)
                .is_some()
        );
    }
    #[test]
    fn changed_folder_access_confirms_the_named_folder_and_exact_audience() {
        let folder: Folder = serde_json::from_value(
            json!({"id":"books","revision":4,"name":"Книги","department":"#project","position":0}),
        )
        .unwrap();
        let deps: Vec<Department> = ["#project", "#ops"]
            .iter()
            .map(|channel| Department {
                channel: (*channel).into(),
                name: "Смена".into(),
            })
            .collect();
        assert_eq!(folder.access_change_question(Some("#project"), &deps), None);
        assert_eq!(
            folder
                .access_change_question(Some("#ops"), &deps)
                .as_deref(),
            Some(
                "Доступ к папке «Книги» и всем её материалам изменится: Смена (#ops). Продолжить?"
            )
        );
        assert_eq!(
            folder.access_change_question(None, &deps).as_deref(),
            Some(
                "Доступ к папке «Книги» и всем её материалам изменится: Вся организация. Продолжить?"
            )
        );
    }
    #[test]
    fn focus_transitions_block_stale_work_until_the_foreground_refresh_is_handled() {
        let mut focus = LibraryFocus::default();
        assert!(focus.ready());
        assert!(focus.changed(false));
        assert!(!focus.ready());
        assert!(!focus.changed(false));
        assert!(focus.take_change());
        assert!(!focus.ready());
        assert!(focus.changed(true));
        assert!(!focus.ready());
        assert!(focus.take_change());
        assert!(focus.ready());
        assert!(!focus.take_change());
    }
    #[test]
    fn missing_folder_audience_never_becomes_global() {
        assert!(
            serde_json::from_value::<Folder>(
                json!({"id":"f","revision":4,"name":"F","position":0})
            )
            .is_err()
        );
        assert!(
            serde_json::from_value::<Folder>(
                json!({"id":"f","revision":4,"name":"F","position":0,"department":null})
            )
            .is_ok()
        );
    }
    #[test]
    fn library_combines_filters_and_keeps_empty_folders() {
        let lib:Library=serde_json::from_value(json!({"folders":[{"id":"p","department":"#ops","position":2,"name":"Смена"},{"id":"a","department":null,"position":0,"name":"Архив"}],"items":[{"id":"doc","folderId":"p","title":"Отчёт","description":"","type":"Шаблон","tags":["Год"],"position":0,"created_at":0,"file":{"id":"f","name":"Report.PDF"}}]})).unwrap();
        assert_eq!(
            lib.rows(&Filters::default()),
            [Row::Folder(1), Row::Folder(0), Row::Item(0)]
        );
        let f = Filters {
            query: "pdf".into(),
            scope: "#ops".into(),
            kind: "file".into(),
            category: "шаблон".into(),
            tag: "год".into(),
            sort: 2,
        };
        assert_eq!(lib.rows(&f), [Row::Folder(0), Row::Item(0)]);
        assert!(
            lib.rows(&Filters {
                scope: "global".into(),
                ..f
            })
            .is_empty()
        );
    }
    #[test]
    fn materials_pin_parent_and_item_before_upload_and_validate_links() {
        let mut f: Folder = serde_json::from_value(
            json!({"id":"f","revision":4,"name":"Новости","position":0,"department":null}),
        )
        .unwrap();
        let it:Item=serde_json::from_value(json!({"id":"x","revision":7,"folderId":"old","position":0,"title":"X","description":"","type":"Файл","tags":[],"created_at":9,"file":{"id":"doc","name":"doc.pdf","size":3}})).unwrap();
        let fields = ItemFields {
            title: " A ",
            description: "",
            category: "Шаблон",
            tags: "Смена, смена, Ночь",
            position: "12",
        };
        let m = item(Some(&it), &f, &fields, Source::Keep).unwrap();
        assert_eq!(
            m.body,
            json!({"folderId":"f","expectedFolderRevision":4,"expectedRevision":7,"title":"A","description":"","type":"Шаблон","tags":["Смена","Ночь"],"position":12,"fileId":"doc"})
        );
        f.revision = None;
        assert!(item(None, &f, &fields, Source::Upload("never-read".into())).is_err());
        assert!(folder(Some(&f), "F", "1", Some("global"), &[]).is_err());
        for bad in [
            "file:///x",
            "https://me@evil.invalid",
            "http://a\\b",
            "https://x%40y/",
            "https:host",
            "https://a/b c",
        ] {
            assert!(link(bad).is_err(), "{bad}");
        }
        assert!(link("https://example.invalid/памятка").is_ok());
    }
    #[test]
    fn item_tag_editor_preserves_the_snapshot_and_accepts_intentional_tag_edits() {
        let folder: Folder = serde_json::from_value(
            json!({"id":"f","revision":1,"name":"Shelf","position":0,"department":null}),
        )
        .unwrap();
        let old: Item = serde_json::from_value(json!({"id":"i","revision":2,"folderId":"f","title":"Guide","type":"Link","description":"Old description","position":0,"created_at":0,"tags":["Research, Development","QA","QA","qa", "[R&D]; \"A\" \\ Б!"],"url":"https://guide.invalid/"})).unwrap();
        let save = |tags: &str| {
            item(
                Some(&old),
                &folder,
                &ItemFields {
                    title: &old.title,
                    description: "New description",
                    category: &old.category,
                    tags,
                    position: "0",
                },
                Source::Link(old.url.clone().unwrap()),
            )
        };
        let displayed = old.editor_tags(); // The formatter used to populate the Win32 control.
        let saved = save(&displayed).unwrap();
        assert_eq!(saved.body["description"], "New description");
        assert_eq!(
            saved.body["tags"],
            json!(old.tags),
            "description-only edit changed stored tags"
        );
        let mut exact = old.tags.clone();
        exact.extend([r#"["literal"]"#.into(), "  Acme, Inc.  ".into()]);
        assert_eq!(
            save(&serde_json::to_string(&exact).unwrap()).unwrap().body["tags"],
            json!(exact)
        );
        assert!(save(r#"["unfinished"#).is_err());
        assert_eq!(
            save(" One, one, , [QA]; R&D!, two ").unwrap().body["tags"],
            json!(["One", "[QA]; R&D!", "two"])
        );
        assert_eq!(save("").unwrap().body["tags"], json!([]));
        let mut max = old.clone();
        max.tags = vec!["\"".repeat(40); 12];
        let text = max.editor_tags();
        assert!(text.encode_utf16().count() <= TAG_EDITOR_LIMIT);
        assert_eq!(edited_tags(&text).unwrap(), max.tags);
        assert!(edited_tags(&"🦀".repeat(21)).is_err());
        max.tags.push("extra".into());
        assert!(edited_tags(&serde_json::to_string(&max.tags).unwrap()).is_err());
    }

    #[test]
    fn department_edits_submit_only_changed_fields_from_the_original_snapshot() {
        let a = " сотрудник/1 ".to_string();
        let b = "legacy.2/%".to_string();
        let original = DepartmentSnapshot {
            department: Department {
                channel: "#ops".into(),
                name: "Смена".into(),
            },
            members: vec![b.clone(), a.clone()],
        };
        let edit = |name, members| department(Some(&original), name, "", members);
        assert_eq!(
            edit("Смена", vec![a.clone()]).unwrap().body,
            json!({"members":[a],"expectedMembers":[b,a]})
        );
        assert_eq!(
            edit("Ночь", vec![a.clone(), b.clone()]).unwrap().body,
            json!({"name":"Ночь"})
        );
        assert_eq!(
            edit("Ночь", vec![]).unwrap().body,
            json!({"name":"Ночь","members":[],"expectedMembers":[b,a]})
        );
        assert!(edit("Смена", vec![a.clone(), b]).is_err());
        assert_eq!(
            department(None, " Ночь ", "ops", vec![a.clone()])
                .unwrap()
                .body,
            json!({"name":"Ночь","channel":"#ops","members":[a]})
        );
    }

    #[test]
    fn account_edits_submit_only_changes_and_pin_only_replaced_memberships() {
        let u: Account = serde_json::from_value(json!({
            "id":"u", "nickname":"writer", "role":"member", "active":1,
            "departments":["#second", "#first"]
        }))
        .unwrap();
        let same = vec!["#first".into(), "#second".into()];
        let edit =
            |password, role, active, deps| account(Some(&u), "", password, role, active, deps);
        assert_eq!(
            edit("", "moderator", true, same.clone()).unwrap().body,
            json!({"role":"moderator"})
        );
        assert_eq!(
            edit("", "member", false, same.clone()).unwrap().body,
            json!({"active":false})
        );
        assert_eq!(
            edit("synthetic-password", "member", true, same.clone())
                .unwrap()
                .body,
            json!({"password":"synthetic-password"})
        );
        assert_eq!(
            edit("", "member", true, vec![]).unwrap().body,
            json!({"departments":[], "expectedDepartments":["#second", "#first"]})
        );
        assert!(
            edit("", "member", true, same).is_err(),
            "no-op must not reset a session"
        );
    }
    #[test]
    fn editing_roster_round_trips_opaque_ids_and_immutable_membership_snapshots() {
        let roster:Roster=serde_json::from_value(json!({"users":[{"id":" участник/1 ","nickname":"bob","active":1,"role":"member","departments":["#ops"]}],"departments":[{"channel":"#ops","name":"Смена"}]})).unwrap();
        let u = &roster.users[0];
        let old = roster.snapshot(&roster.departments[0]);
        let d = department(Some(&old), "Ночь", "", vec![]).unwrap();
        assert_eq!(
            d.body,
            json!({"name":"Ночь","members":[],"expectedMembers":[" участник/1 "]})
        );
        assert_eq!(d.path().unwrap(), "api/admin/departments/%23ops");
        let a = account(Some(u), "", "", "moderator", false, vec![]).unwrap();
        assert_eq!(
            a.body,
            json!({"role":"moderator","active":false,"departments":[],"expectedDepartments":["#ops"]})
        );
        assert_eq!(
            a.path().unwrap(),
            "api/admin/users/%20%D1%83%D1%87%D0%B0%D1%81%D1%82%D0%BD%D0%B8%D0%BA%2F1%20"
        );
        assert!(account(None, "alice", "short", "admin", true, vec![]).is_err());
    }
    #[test]
    fn room_requires_deliberate_current_audience_and_publisher() {
        let deps = vec![Department {
            channel: "#ops".into(),
            name: "Смена".into(),
        }];
        let work = room(" Новости ", "news", "channel", Some("#ops"), &deps).unwrap();
        assert_eq!(
            work.body,
            json!({"name":"Новости","channel":"#news","kind":"channel","department":"#ops"})
        );
        assert!(!work.group.writable("member"));
        assert!(work.group.writable("moderator"));
        assert!(room("A", "a", "chat", None, &deps).is_err());
        assert!(room("A", "a", "chat", Some("#gone"), &deps).is_err());
        assert_eq!(
            room("A", "a", "chat", Some("global"), &deps).unwrap().body["department"],
            Value::Null
        );
    }
}
