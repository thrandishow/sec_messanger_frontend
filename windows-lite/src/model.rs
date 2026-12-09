use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

#[derive(Clone, Debug, Deserialize, Eq, PartialEq)]
pub struct User {
    pub id: String,
    pub nickname: String,
    pub role: String,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Channel {
    pub channel: String,
    pub name: String,
    pub kind: Option<RoomKind>,
    pub department: Option<String>,
    #[serde(rename = "canWrite")]
    pub can_write: Option<bool>,
}
#[derive(Clone, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum RoomKind {
    Chat,
    Channel,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Department {
    pub channel: String,
    pub name: String,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Contact {
    pub nickname: String,
}
#[derive(Clone, Debug, Default, Deserialize)]
pub struct Directory {
    pub channels: Vec<Channel>,
    pub departments: Option<Vec<Department>>,
    #[serde(default)]
    pub users: Vec<Contact>,
    #[serde(default)]
    pub conversations: Vec<String>,
}
impl Directory {
    pub fn room(&self, target: &str) -> Option<&Channel> {
        self.channels.iter().find(|room| room.channel == target)
    }
    pub fn contains(&self, target: &str) -> bool {
        if target.starts_with('#') {
            return self.room(target).is_some();
        }
        !target.is_empty()
            && (self.users.iter().any(|u| u.nickname == target)
                || self.conversations.iter().any(|n| n == target))
    }
    pub fn may_post(&self, target: &str, user: &User) -> bool {
        if !target.starts_with('#') {
            return target != user.nickname && self.contains(target);
        }
        self.room(target).is_some_and(|room| {
            room.can_write.unwrap_or_else(|| {
                // Only the old directory (no workspace metadata) used role-based announcements.
                self.departments.is_none()
                    && room.kind.is_none()
                    && room.department.is_none()
                    && (target != "#announcements"
                        || matches!(user.role.as_str(), "admin" | "moderator"))
            })
        })
    }
    /// Headings intentionally have no target and can never become broker subscriptions.
    pub fn rows(&self, me: &str, query: &str) -> Vec<(Option<String>, String)> {
        let query = query.to_lowercase();
        let mut rows = Vec::new();
        let mut group = |name: &str, entries: Vec<(&str, String)>| {
            let all = name.to_lowercase().contains(&query);
            let start = rows.len();
            for (key, label) in entries {
                if all
                    || key.to_lowercase().contains(&query)
                    || label.to_lowercase().contains(&query)
                {
                    if rows.len() == start {
                        rows.push((None, name.to_owned()));
                    }
                    rows.push((Some(key.to_owned()), label));
                }
            }
        };
        let mut buckets: BTreeMap<Option<&str>, Vec<_>> = BTreeMap::new();
        for room in &self.channels {
            let kind = if room.kind == Some(RoomKind::Channel) {
                "Канал"
            } else {
                "Чат"
            };
            buckets
                .entry(room.department.as_deref())
                .or_default()
                .push((room.channel.as_str(), format!("{kind} · {}", room.name)));
        }
        group("Вне отделов", buckets.remove(&None).unwrap_or_default());
        for department in self.departments.iter().flatten() {
            group(
                &department.name,
                buckets
                    .remove(&Some(&department.channel))
                    .unwrap_or_default(),
            );
        }
        for (id, entries) in buckets {
            if let Some(id) = id {
                group(id, entries);
            }
        }
        let mut seen = HashSet::new();
        group(
            "Личные сообщения",
            self.users
                .iter()
                .map(|u| &u.nickname)
                .chain(&self.conversations)
                .filter(|n| {
                    !n.is_empty() && !n.starts_with('#') && n.as_str() != me && seen.insert(*n)
                })
                .map(|n| (n.as_str(), n.to_owned()))
                .collect(),
        );
        rows
    }
}
#[derive(Clone, Debug, Deserialize)]
pub struct Attachment {
    pub id: String,
    pub name: String,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Letter {
    pub id: i64,
    pub time: String,
    pub from: String,
    pub text: String,
    pub attachment: Option<Attachment>,
}
#[derive(Debug, Deserialize)]
pub struct Page {
    pub messages: Vec<Letter>,
    #[serde(rename = "nextBefore")]
    pub next: Option<i64>,
}

/// Only the currently subscribed room can supply online DM choices. A global
/// directory entry alone does not mean someone is online; a QUIT has no channel.
#[derive(Clone, Debug, Default)]
pub struct Presence {
    pub joined: bool,
    pub peers: BTreeSet<String>,
}
impl Presence {
    pub fn update(&mut self, target: &str, me: &str, frame: &serde_json::Value) -> bool {
        let kind = frame["type"].as_str().unwrap_or("");
        if !target.starts_with('#') || (kind != "quit" && frame["channel"].as_str() != Some(target))
        {
            return false;
        }
        fn nickname(v: &serde_json::Value) -> Option<&str> {
            v.as_str().filter(|s| {
                (3..=24).contains(&s.len())
                    && s.as_bytes()[0].is_ascii_lowercase()
                    && s.bytes()
                        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
            })
        }
        if kind == "names" {
            let Some(members) = frame["members"].as_array() else {
                return false;
            };
            let mut peers: BTreeSet<_> = members
                .iter()
                .filter_map(|m| nickname(&m["nickname"]))
                .map(str::to_owned)
                .collect();
            self.joined = peers.remove(me);
            self.peers = if self.joined { peers } else { BTreeSet::new() };
            return true;
        }
        let Some(who) = nickname(&frame["nickname"]) else {
            return false;
        };
        match (kind, who == me) {
            ("join", true) => {
                self.joined = true;
                true
            }
            ("part" | "quit", true) => {
                *self = Self::default();
                true
            }
            ("join", false) if self.joined => self.peers.insert(who.into()),
            ("part" | "quit", false) => self.peers.remove(who),
            _ => false,
        }
    }
}

#[derive(Default)]
pub struct View {
    pub account: Option<User>,
    pub directory: Directory,
    pub shown: Vec<Option<String>>,
    pub target: String,
    pub timeline: Timeline,
    pub drafts: HashMap<String, String>,
    pub unseen: HashMap<String, u32>,
    pub attachments: Vec<Attachment>,
    pub https_verified: bool,
    pub connected: bool,
    pub joined: bool,
    pub peers: Vec<String>,
    pub pending: bool,
}
impl View {
    pub fn begin_session_check(&mut self, draft: String) {
        self.https_verified = false;
        self.connected = false;
        self.pending = false;
        self.suspend_directory(draft);
        self.shown.clear();
    }
    pub fn workspace_available(&self) -> bool {
        self.https_verified && self.account.is_some() && !self.pending
    }
    pub fn take_confirmed_room(&self, created: &mut Option<String>) -> Option<String> {
        if self.workspace_available() && self.directory.room(created.as_deref()?).is_some() {
            created.take()
        } else {
            None
        }
    }
    pub fn may_post(&self) -> bool {
        self.account
            .as_ref()
            .is_some_and(|u| self.directory.may_post(&self.target, u))
    }
    pub fn title(&self) -> String {
        if self.target.is_empty() {
            return "Нет доступного чата".into();
        }
        let name = self
            .directory
            .room(&self.target)
            .map(|r| r.name.as_str())
            .unwrap_or(&self.target);
        if self.may_post() {
            name.into()
        } else {
            format!("{name} · Только чтение")
        }
    }
    fn clear_open(&mut self) {
        self.target.clear();
        self.timeline = Timeline::default();
        self.attachments.clear();
        self.peers.clear();
        self.joined = false;
    }
    pub fn suspend_directory(&mut self, draft: String) {
        // Network errors do not establish revocation. Keep drafts in memory, but do
        // not expose a target or its history until a successful catalog validates it.
        if !self.target.is_empty() {
            self.drafts.insert(self.target.clone(), draft);
        }
        self.clear_open();
        self.directory = Directory::default();
    }
    /// Return true if controls showing the old conversation must also be cleared.
    pub fn replace_directory(&mut self, next: Directory) -> bool {
        self.drafts.retain(|t, _| next.contains(t));
        self.unseen.retain(|t, _| next.contains(t));
        let removed = !self.target.is_empty() && !next.contains(&self.target);
        if removed {
            self.clear_open();
        }
        self.directory = next;
        removed
    }
}

/// Only the open conversation keeps message bodies. Older pages are fetched on demand.
#[derive(Default)]
pub struct Timeline {
    pub messages: BTreeMap<i64, Letter>,
    pub older: Option<i64>,
    pub browsing_past: bool,
}
impl Timeline {
    pub fn snapshot(&mut self, page: Page) {
        self.messages.clear();
        self.page(page, None);
    }
    pub fn live(&mut self, m: Letter) {
        if self.browsing_past {
            return;
        }
        self.messages.insert(m.id, m);
        while self.messages.len() > 100 {
            self.messages.pop_first();
            self.older = self.messages.first_key_value().map(|(id, _)| *id);
        }
    }
    pub fn page(&mut self, page: Page, before: Option<i64>) {
        if before.is_some() || self.browsing_past {
            self.messages.clear();
        }
        self.browsing_past = before.is_some();
        self.older = page.next;
        for m in page.messages {
            self.messages.insert(m.id, m);
        }
        while self.messages.len() > 100 {
            self.messages.pop_first();
            self.older = self.messages.first_key_value().map(|(id, _)| *id);
        }
    }
}

pub fn valid_text(text: &str) -> bool {
    !text.trim().is_empty() && text.len() <= 350 && !text.chars().any(|c| c.is_ascii_control())
}
pub fn readable_error(code: &str) -> String {
    match code {
        "INVALID_CREDENTIALS" => "Неверный ник или пароль.",
        "INVALID_INPUT" | "INVALID_COMMAND" => "Проверьте введённые данные.",
        "UNAUTHORIZED" => "Сессия завершилась. Войдите снова.",
        "FORBIDDEN" => "Недостаточно прав.",
        "STALE_MEMBERSHIP" => "Состав отдела изменён другим администратором. Изменения не сохранены. Откройте обновлённую карточку.",
        "STALE_RESOURCE" => "Материал или его папка изменились. Откройте запись заново и проверьте аудиторию.",
        "FOLDER_NOT_EMPTY" => "Сначала перенесите или удалите все материалы папки.",
        "LAST_ADMIN" => "Нельзя отключить или понизить последнего администратора.",
        "ALREADY_EXISTS" | "NICKNAME_TAKEN" => "Это имя или адрес уже заняты.",
        "STORAGE_FULL" => "Хранилище файлов заполнено.",
        "ORIGIN_DENIED" => "Проверьте адрес сервера в ALLOWED_ORIGINS.",
        "ALREADY_CONNECTED" | "BROKER_DUPLICATE_NICK" => {
            "Аккаунт открыт на другом устройстве. Закройте другой клиент."
        }
        "BROKER_RECIPIENT_OFFLINE" => "Собеседник не в сети. Текст сохранён в поле ввода.",
        "NOT_JOINED" => "Дождитесь входа в группу.",
        "NOT_FOUND" => "Документ или чат недоступен.",
        "MESSAGE_PENDING" => "Дождитесь подтверждения предыдущего сообщения.",
        "MESSAGE_TIMEOUT" => "Сервер не подтвердил сообщение. Проверьте историю перед повтором.",
        "RATE_LIMITED" => "Слишком много запросов. Подождите немного.",
        _ => return format!("Сервер отклонил запрос ({code})."),
    }
    .into()
}

#[cfg(test)]
mod tests {
    use super::*;
    fn letter(id: i64) -> Letter {
        Letter {
            id,
            from: "kate".into(),
            time: String::new(),
            text: id.to_string(),
            attachment: None,
        }
    }
    #[test]
    fn history_merges_with_live_events_and_stays_bounded() {
        let mut t = Timeline::default();
        t.live(letter(51));
        t.page(
            Page {
                messages: (1..=51).map(letter).collect(),
                next: Some(1),
            },
            None,
        );
        assert_eq!(t.messages.len(), 51);
        for i in 52..=120 {
            t.live(letter(i));
        }
        assert_eq!(t.messages.len(), 100);
        assert_eq!(t.older, Some(21));
        t.page(
            Page {
                messages: (1..21).map(letter).collect(),
                next: None,
            },
            Some(21),
        );
        t.live(letter(121));
        assert_eq!(t.messages.len(), 20);
    }
    #[test]
    fn groups_authorized_rooms_by_department_and_keeps_direct_history() {
        let d: Directory = serde_json::from_value(serde_json::json!({
            "departments":[{"channel":"#eng","name":"Инженеры"},{"channel":"#ops","name":"Смена"}],
            "channels":[
                {"channel":"#ops-news","name":"Новости","kind":"channel","department":"#ops","canWrite":false},
                {"channel":"#coffee","name":"Кофе","kind":"chat","department":null,"canWrite":true},
                {"channel":"#eng-help","name":"Помощь","kind":"chat","department":"#eng","canWrite":true}],
            "users":[{"nickname":"me"},{"nickname":"bob"}],"conversations":["archived","bob"]
        })).unwrap();
        let rows = d.rows("me", "");
        let actual: Vec<_> = rows
            .iter()
            .map(|(key, name)| (key.as_deref(), name.as_str()))
            .collect();
        assert_eq!(
            actual,
            [
                (None, "Вне отделов"),
                (Some("#coffee"), "Чат · Кофе"),
                (None, "Инженеры"),
                (Some("#eng-help"), "Чат · Помощь"),
                (None, "Смена"),
                (Some("#ops-news"), "Канал · Новости"),
                (None, "Личные сообщения"),
                (Some("bob"), "bob"),
                (Some("archived"), "archived")
            ]
        );
        assert_eq!(d.rows("me", "СМЕНА"), rows[4..6]);
        assert!(d.rows("me", "not found").is_empty());
    }
    #[test]
    fn write_capability_comes_from_the_current_directory_not_role_or_room_kind() {
        let admin = User {
            id: "a".into(),
            nickname: "alice".into(),
            role: "admin".into(),
        };
        let member = User {
            id: "b".into(),
            nickname: "bob".into(),
            role: "member".into(),
        };
        let modern: Directory =
            serde_json::from_value(serde_json::json!({"departments":[], "channels":[
            {"channel":"#quiet","name":"Quiet","kind":"chat","canWrite":false},
            {"channel":"#announcements","name":"News","kind":"channel","canWrite":true},
            {"channel":"#incomplete","name":"Missing flag"}], "users":[{"nickname":"peer"}]}))
            .unwrap();
        assert!(!modern.may_post("#quiet", &admin));
        assert!(modern.may_post("#announcements", &member));
        assert!(!modern.may_post("#incomplete", &admin));
        assert!(!modern.may_post("#revoked", &admin));
        assert!(modern.may_post("peer", &member));
        assert!(!modern.may_post("", &member));
        let old: Directory = serde_json::from_value(serde_json::json!({"channels":[
            {"channel":"#general","name":"Chat"},{"channel":"#announcements","name":"News"}], "users":[]})).unwrap();
        assert!(old.may_post("#general", &member));
        assert!(!old.may_post("#announcements", &member));
        assert!(old.may_post("#announcements", &admin));
    }
    #[test]
    fn a_revoked_room_loses_its_open_history_attachments_draft_and_counter() {
        let mut v = View {
            target: "#revoked".into(),
            joined: true,
            ..Default::default()
        };
        v.timeline.live(letter(71));
        v.attachments.push(Attachment {
            id: "file".into(),
            name: "secret".into(),
        });
        v.drafts.insert("#revoked".into(), "draft".into());
        v.drafts.insert("bob".into(), "keep".into());
        v.unseen.insert("#revoked".into(), 5);
        let d = || {
            serde_json::from_value(serde_json::json!({"channels":[],"users":[{"nickname":"bob"}]}))
                .unwrap()
        };
        assert!(v.replace_directory(d()));
        assert!(
            v.target.is_empty()
                && !v.joined
                && v.attachments.is_empty()
                && v.timeline.messages.is_empty()
        );
        assert!(!v.drafts.contains_key("#revoked") && !v.unseen.contains_key("#revoked"));
        assert_eq!(v.drafts["bob"], "keep");
        v.target = "bob".into();
        v.timeline.live(letter(72));
        assert!(!v.replace_directory(d()));
        assert!(v.timeline.messages.contains_key(&72));
    }
    #[test]
    fn permission_downgrade_keeps_the_open_room_but_labels_it_read_only() {
        let mut v = View {
            target: "#team".into(),
            account: Some(User {
                id: "b".into(),
                nickname: "bob".into(),
                role: "admin".into(),
            }),
            ..Default::default()
        };
        let dir = |flag| {
            serde_json::from_value(serde_json::json!({"departments":[], "channels":[
            {"channel":"#team","name":"Сводки","kind":"channel","canWrite":flag}]}))
            .unwrap()
        };
        v.replace_directory(dir(true));
        assert_eq!(v.title(), "Сводки");
        v.timeline.live(letter(7));
        assert!(!v.replace_directory(dir(false)));
        assert_eq!(v.title(), "Сводки · Только чтение");
        assert!(v.timeline.messages.contains_key(&7));
    }
    #[test]
    fn pending_identity_check_has_no_private_view_and_logout_discards_all_drafts() {
        let mut v = View {
            account: Some(User {
                id: "member-id".into(),
                nickname: "alice".into(),
                role: "member".into(),
            }),
            https_verified: true,
            connected: false,
            ..Default::default()
        };
        assert!(
            v.workspace_available(),
            "a verified HTTPS session does not need WSS"
        );
        v.connected = true;
        v.target = "#private".into();
        v.joined = true;
        v.timeline.live(letter(71));
        v.attachments.push(Attachment {
            id: "fixture".into(),
            name: "private".into(),
        });
        v.shown.push(Some(v.target.clone()));
        v.begin_session_check("unsent".into());
        assert!(!v.workspace_available() && !v.connected && !v.joined && v.target.is_empty());
        assert!(v.shown.is_empty() && v.timeline.messages.is_empty() && v.attachments.is_empty());
        assert!(!v.directory.contains("#private"));
        assert_eq!(v.drafts["#private"], "unsent"); // not in a control while /me is pending
        v = View::default(); // LoggedOut replaces, never reuses, the signed-in model.
        assert!(v.account.is_none() && v.drafts.is_empty() && v.unseen.is_empty());
    }
    #[test]
    fn failed_directory_refresh_hides_stale_content_without_losing_an_authorized_draft() {
        let mut v = View {
            target: "#room".into(),
            joined: true,
            ..Default::default()
        };
        v.timeline.live(letter(4));
        v.suspend_directory("still typing".into());
        assert!(
            v.target.is_empty() && v.timeline.messages.is_empty() && !v.joined && !v.may_post()
        );
        let next = serde_json::from_value(
            serde_json::json!({"channels":[{"channel":"#room","name":"Room","canWrite":true}]}),
        )
        .unwrap();
        v.replace_directory(next);
        assert_eq!(v.drafts["#room"], "still typing");
        v.replace_directory(Directory::default());
        assert!(!v.drafts.contains_key("#room"));
    }
    #[test]
    fn resync_replaces_a_gapped_old_timeline_instead_of_splicing_unrelated_pages() {
        let mut t = Timeline::default();
        t.live(letter(7));
        t.snapshot(Page {
            messages: vec![letter(250), letter(251)],
            next: Some(250),
        });
        assert_eq!(t.messages.keys().copied().collect::<Vec<_>>(), [250, 251]);
        assert_eq!(t.older, Some(250));
        assert!(!t.browsing_past);
    }
    #[test]
    fn validates_the_server_byte_limit() {
        assert!(valid_text(&"я".repeat(175)));
        assert!(!valid_text(&"я".repeat(176)));
        assert!(!valid_text("первая\nстрока"));
    }
}
