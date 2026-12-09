use crate::{
    activity::{Activity, EMOJI},
    api::Login,
    model::*,
    qa_receipts::{Code, Stage, record},
    receipts::{DisplayMap, Dwell, Evidence, Lease, ReadQueue, Transcript},
    viewport::{self, Surface},
    worker::{self, Action, Command, Event as Update},
};
mod workspace;
use native_windows_derive::NwgUi;
use nwg::NativeUi;
use std::{
    cell::{Cell, RefCell},
    path::PathBuf,
    rc::Rc,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc,
    },
    time::Instant,
};
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use workspace::{Desk, DeskState, Editor};

// One inspector displays one complete message. Closing or replacing it cancels queued reads.
struct Inspection {
    id: i64,
    open: Arc<AtomicBool>,
    summary: Option<Activity>,
    busy: bool,
    dirty: bool,
    map: DisplayMap,
}
#[derive(Default)]
struct MessageChoice {
    id: i64,
    label: String,
}
impl std::fmt::Display for MessageChoice {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.label)
    }
}

#[derive(Default, NwgUi)]
pub struct App {
    #[nwg_control(size:(450,322), title:"Шифр-связь — Вход", flags:"WINDOW|MINIMIZE_BOX|VISIBLE")]
    #[nwg_events(OnWindowClose:[nwg::stop_thread_dispatch()])]
    login: nwg::Window,
    #[nwg_control(parent:login,text:"Адрес сервера",position:(18,14),size:(410,20))]
    address_label: nwg::Label,
    #[nwg_control(parent:login,position:(18,38),size:(414,28),placeholder_text:Some("192.168.1.10:8443"),focus:true)]
    address: nwg::TextInput,
    #[nwg_control(parent:login,text:"Ник",position:(18,75),size:(195,20))]
    nick_label: nwg::Label,
    #[nwg_control(parent:login,text:"Пароль",position:(233,75),size:(195,20))]
    password_label: nwg::Label,
    #[nwg_control(parent:login,position:(18,98),size:(198,28),limit:24)]
    nick: nwg::TextInput,
    #[nwg_control(parent:login,position:(233,98),size:(199,28),limit:128,password:Some('●'))]
    #[nwg_events(OnKeyEnter:[App::sign_in])]
    password: nwg::TextInput,
    #[nwg_control(parent:login,text:"Корневой сертификат сервера",position:(18,141),size:(414,20))]
    ca_label: nwg::Label,
    #[nwg_control(parent:login,text:"Выбрать ca.crt…",position:(18,165),size:(150,30))]
    #[nwg_events(OnButtonClick:[App::certificate])]
    ca_button: nwg::Button,
    #[nwg_control(parent:login,text:"Доверенные сертификаты Windows",position:(179,171),size:(253,24))]
    ca_name: nwg::Label,
    #[nwg_control(parent:login,text:"Войти",position:(18,211),size:(414,35))]
    #[nwg_events(OnButtonClick:[App::sign_in])]
    enter: nwg::Button,
    #[nwg_control(parent:login,text:"Подключитесь к локальной сети сервера.",position:(18,255),size:(414,62))]
    login_status: nwg::Label,

    #[nwg_control(size:(880,540),title:"Шифр-связь — Чаты",flags:"MAIN_WINDOW")]
    #[nwg_events(OnWindowClose:[nwg::stop_thread_dispatch()], OnResize:[App::resize], OnMinMaxInfo:[App::min_size(EVT_DATA)])]
    window: nwg::Window,
    #[nwg_control(parent:window,text:"Чаты")]
    caption: nwg::Label,
    #[nwg_control(parent:window,placeholder_text:Some("Поиск чата или сотрудника"))]
    #[nwg_events(OnTextInput:[App::filter])]
    search: nwg::TextInput,
    #[nwg_control(parent:window)]
    #[nwg_events(OnListBoxSelect:[App::select])]
    chats: nwg::ListBox<String>,
    #[nwg_control(parent:window,text:"В сети в этой комнате")]
    peers_label: nwg::Label,
    #[nwg_control(parent:window)]
    peers: nwg::ComboBox<String>,
    #[nwg_control(parent:window,text:"Написать лично")]
    #[nwg_events(OnButtonClick:[App::pick_participant])]
    peer_dm: nwg::Button,
    #[nwg_control(parent:window,text:"Сообщения")]
    title: nwg::Label,
    #[nwg_control(parent:window,text:"Раньше")]
    #[nwg_events(OnButtonClick:[App::older])]
    earlier: nwg::Button,
    #[nwg_control(parent:window,text:"К новым")]
    #[nwg_events(OnButtonClick:[App::latest])]
    newest: nwg::Button,
    #[nwg_control(parent:window,readonly:true,flags:"VISIBLE|VSCROLL|AUTOVSCROLL|TAB_STOP",limit:160000)]
    history: nwg::TextBox,
    #[nwg_control(parent:window)]
    messages: nwg::ComboBox<MessageChoice>,
    #[nwg_control(parent:window,text:"Сведения…")]
    #[nwg_events(OnButtonClick:[App::inspect])]
    inspect_btn: nwg::Button,
    #[nwg_control(parent:window)]
    files: nwg::ComboBox<String>,
    #[nwg_control(parent:window,text:"Сохранить…")]
    #[nwg_events(OnButtonClick:[App::save_file])]
    save: nwg::Button,
    #[nwg_control(parent:window,placeholder_text:Some("Сообщение"),limit:350)]
    #[nwg_events(OnKeyEnter:[App::send])]
    draft: nwg::TextInput,
    #[nwg_control(parent:window,text:"Файл…")]
    #[nwg_events(OnButtonClick:[App::attach])]
    attach: nwg::Button,
    #[nwg_control(parent:window,text:"Отправить")]
    #[nwg_events(OnButtonClick:[App::send])]
    send_btn: nwg::Button,
    #[nwg_control(parent:window,text:"Подключение…")]
    status: nwg::Label,
    #[nwg_control(parent:window,text:"Подключить")]
    #[nwg_events(OnButtonClick:[App::reconnect])]
    retry: nwg::Button,
    #[nwg_control(parent:window,text:"Обновить список")]
    #[nwg_events(OnButtonClick:[App::retry_catalog])]
    catalog_retry: nwg::Button,
    #[nwg_control(parent:window,text:"Выйти")]
    #[nwg_events(OnButtonClick:[App::logout])]
    logout_btn: nwg::Button,
    #[nwg_control(parent:window,text:"Разделы…")]
    #[nwg_events(OnButtonClick:[App::open_desk])]
    desk_btn: nwg::Button,
    #[nwg_control(parent:Some(&data.window),size:(642,482),title:"Рабочее пространство",flags:"WINDOW",center:true)]
    #[nwg_events(OnWindowClose:[App::desk_close_event(SELF,EVT_DATA)])]
    desk_window: nwg::Window,
    #[nwg_partial(parent:desk_window)]
    #[nwg_events((resources, OnButtonClick):[App::resources], (users,OnButtonClick):[App::users], (departments,OnButtonClick):[App::departments], (audit,OnButtonClick):[App::audit], (room,OnButtonClick):[App::new_room], (refresh,OnButtonClick):[App::desk_refresh], (create,OnButtonClick):[App::desk_create], (add_item,OnButtonClick):[App::new_item], (edit,OnButtonClick):[App::desk_edit], (remove,OnButtonClick):[App::desk_delete], (action,OnButtonClick):[App::desk_action], (older,OnButtonClick):[App::audit_older], (list,OnListBoxSelect):[App::desk_selection], (query,OnTextInput):[App::desk_filter], (scope,OnComboxBoxSelection):[App::desk_filter], (sort,OnComboxBoxSelection):[App::desk_filter], (kind,OnComboxBoxSelection):[App::desk_filter], (category,OnComboxBoxSelection):[App::desk_filter], (tag,OnComboxBoxSelection):[App::desk_filter])]
    desk: Desk,
    #[nwg_control(parent:Some(&data.desk_window),size:(560,485),title:"Редактор",flags:"WINDOW",center:true)]
    #[nwg_events(OnWindowClose:[App::editor_close_event(SELF,EVT_DATA)])]
    edit_window: nwg::Window,
    #[nwg_partial(parent:edit_window)]
    #[nwg_events((save,OnButtonClick):[App::desk_save],(cancel,OnButtonClick):[App::cancel_editor],(pick,OnButtonClick):[App::pick_document],(kind,OnComboxBoxSelection):[App::source_changed])]
    editor: Editor,
    desk_state: RefCell<DeskState>,
    desk_epoch: Arc<AtomicU64>,
    desk_focus: Cell<crate::workspace::LibraryFocus>,
    created_room: RefCell<Option<String>>,
    #[nwg_control(parent:window,text:"Веб-клиент ↗")]
    #[nwg_events(OnButtonClick:[App::open_web])]
    web_btn: nwg::Button,

    #[nwg_control(parent:Some(&data.window),size:(488,370),title:"Сведения о сообщении",flags:"WINDOW",center:true)]
    #[nwg_events(OnWindowClose:[App::close_panel(SELF,EVT_DATA)])]
    inspector: nwg::Window,
    #[nwg_control(parent:inspector,position:(12,12),size:(464,100),readonly:true,flags:"VISIBLE|VSCROLL|TAB_STOP")]
    inspected_message: nwg::TextBox,
    #[nwg_control(parent:inspector,position:(12,121),size:(464,156),readonly:true,flags:"VISIBLE|VSCROLL|TAB_STOP",limit:240000)]
    activity_text: nwg::TextBox,
    #[nwg_control(parent:inspector,position:(12,288),size:(76,230))]
    #[nwg_events(OnComboxBoxSelection:[App::activity_controls])]
    emoji: nwg::ComboBox<String>,
    #[nwg_control(parent:inspector,position:(96,287),size:(152,29),text:"Добавить реакцию")]
    #[nwg_events(OnButtonClick:[App::react])]
    react_btn: nwg::Button,
    #[nwg_control(parent:inspector,position:(257,287),size:(219,29),text:"Отметить прочитанным")]
    #[nwg_events(OnButtonClick:[App::mark_read])]
    read_btn: nwg::Button,
    #[nwg_control(parent:inspector,position:(12,327),size:(130,29),text:"Обновить")]
    #[nwg_events(OnButtonClick:[App::refresh_inspection])]
    refresh_btn: nwg::Button,
    #[nwg_control(parent:inspector,position:(346,327),size:(130,29),text:"Закрыть")]
    #[nwg_events(OnButtonClick:[App::hide_panel])]
    close_btn: nwg::Button,
    #[nwg_control(parent:login)]
    #[nwg_events(OnNotice:[App::receive])]
    notice: nwg::Notice,

    tx: RefCell<Option<UnboundedSender<Command>>>,
    rx: RefCell<Option<mpsc::Receiver<Update>>>,
    ca: RefCell<Option<PathBuf>>,
    state: RefCell<View>,
    filtering: Cell<bool>,
    panel: RefCell<Option<Inspection>>,
    web_url: RefCell<Option<reqwest::Url>>,
    epoch: Arc<AtomicU64>,
    main_revision: Arc<AtomicU64>,
    panel_revision: Arc<AtomicU64>,
    display_map: RefCell<DisplayMap>,
    dwell: RefCell<Dwell<(u64, u64, Evidence)>>,
    receipts: RefCell<ReadQueue>,
    scope: Cell<u64>,
}

impl App {
    fn invalidate(&self) {
        self.epoch.fetch_add(1, Ordering::AcqRel);
    }
    fn change_view(&self) {
        self.invalidate();
        self.scope.set(0);
        self.receipts.borrow_mut().change_view();
    }
    fn receipt_tick(&self) {
        let now = Instant::now();
        let epoch = self.epoch.load(Ordering::Acquire);
        let display = viewport::display();
        record(Stage::Clock, Code::Tick);
        let sampled = (|| {
            let scope = self.scope.get();
            if scope == 0 {
                return Err(Code::Scope);
            }
            if display & 1 == 0 {
                return Err(viewport::power_reason(display));
            }
            // A timer in a nested/modal message loop must not borrow a half-rendered view.
            let s = self.state.try_borrow().map_err(|_| Code::Borrowed)?;
            if !s.connected || !s.directory.contains(&s.target) || s.account.is_none() {
                return Err(Code::Directory);
            }
            let queue = self.receipts.try_borrow().map_err(|_| Code::Borrowed)?;
            if !queue.available(now) {
                return Err(Code::QueueBusy);
            }
            let owner = self.window.handle.hwnd().ok_or(Code::Handle)? as usize;
            let inspector = Surface {
                owner,
                top: self.inspector.handle.hwnd().ok_or(Code::Handle)? as usize,
                edit: self.inspected_message.handle.hwnd().ok_or(Code::Handle)? as usize,
            };
            let main = Surface {
                owner,
                top: owner,
                edit: self.history.handle.hwnd().ok_or(Code::Handle)? as usize,
            };
            let sample = |surface: Surface, map: &DisplayMap, revision: &AtomicU64| {
                let spans: Vec<_> = map
                    .spans(revision.load(Ordering::Acquire))
                    .ok_or(Code::Map)?
                    .iter()
                    .filter(|b| !queue.seen(b.id))
                    .cloned()
                    .collect();
                Ok((surface, map.len, surface.sample(map.len, &spans)?))
            };
            let (surface, len, evidence) = if inspector.foreground() {
                let p = self.panel.try_borrow().map_err(|_| Code::Borrowed)?;
                let p = p.as_ref().ok_or(Code::Panel)?;
                if !s.timeline.messages.contains_key(&p.id) {
                    return Err(Code::Panel);
                }
                sample(inspector, &p.map, &self.panel_revision)?
            } else if main.foreground() {
                let map = self.display_map.try_borrow().map_err(|_| Code::Borrowed)?;
                sample(main, &map, &self.main_revision)?
            } else {
                return Err(Code::Foreground);
            };
            if self.epoch.load(Ordering::Acquire) != epoch || viewport::display() != display {
                return Err(Code::ViewChanged);
            }
            Ok((surface, len, evidence, scope, s.target.clone()))
        })()
        .inspect_err(|&code| record(Stage::Ui, code))
        .ok();
        let proof = sampled
            .as_ref()
            .map(|(_, _, e, _, _)| (epoch, display, e.clone()));
        if !self.dwell.borrow_mut().observe(now, proof) {
            if sampled.is_some() {
                record(Stage::Ui, Code::Dwell);
            }
            return;
        }
        let Some((surface, len, evidence, scope, target)) = sampled else {
            return;
        };
        let Some(ticket) = self.receipts.borrow_mut().begin(now) else {
            record(Stage::Ui, Code::QueueBusy);
            return;
        };
        let epoch_clock = self.epoch.clone();
        let spans = evidence
            .bodies
            .iter()
            .map(|(b, _)| b.clone())
            .collect::<Vec<_>>();
        let lease = Lease {
            epoch,
            sample: evidence,
            issued: now,
        };
        let sent = self.queue(Command::VisibleRead(
            target,
            scope,
            ticket,
            Box::new(move || {
                if epoch_clock.load(Ordering::Acquire) != epoch
                    || viewport::display() != display
                    || lease.expired(Instant::now())
                {
                    record(Stage::Worker, Code::LeaseStale);
                    return Vec::new();
                }
                let fresh = surface.sample(len, &spans);
                if surface.foreground()
                    && viewport::display() == display
                    && lease.valid(
                        epoch_clock.load(Ordering::Acquire),
                        Instant::now(),
                        fresh.as_ref().ok(),
                    )
                {
                    spans.into_iter().map(|b| b.id).collect()
                } else {
                    record(Stage::Worker, fresh.err().unwrap_or(Code::LeaseMismatch));
                    Vec::new()
                }
            }),
        ));
        record(
            Stage::Ui,
            if sent {
                Code::Dispatch
            } else {
                Code::DispatchFailed
            },
        );
    }
    fn start(&self) {
        if let Some(saved) = crate::preferences::Preferences::load() {
            self.address.set_text(&saved.address);
            self.nick.set_text(&saved.nickname);
            if let Some(path) = &saved.ca_file {
                self.ca_name
                    .set_text(&path.file_name().unwrap_or_default().to_string_lossy());
            }
            self.ca.replace(saved.ca_file);
        }
        self.emoji
            .set_collection(EMOJI.iter().map(|s| s.to_string()).collect());
        self.emoji.set_selection(Some(0));
        let (tx, commands) = unbounded_channel();
        let (events, rx) = mpsc::channel();
        self.tx.replace(Some(tx));
        self.rx.replace(Some(rx));
        let notice = self.notice.sender();
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("network runtime");
            runtime.block_on(worker::run(commands, |event| {
                if events.send(event).is_ok() {
                    notice.notice();
                }
            }));
        });
    }
    fn queue(&self, c: Command) -> bool {
        self.tx
            .borrow()
            .as_ref()
            .is_some_and(|tx| tx.send(c).is_ok())
    }
    fn min_size(data: &nwg::EventData) {
        data.on_min_max().set_min_size(660, 400);
    }
    fn resize(&self) {
        let (w, h) = self.window.size();
        let (w, h) = (w as i32, h as i32);
        let left = (w / 4).clamp(160, 255);
        let x = left + 23;
        let right = w - x - 12;
        macro_rules! place {
            ($c:ident,$x:expr,$y:expr,$w:expr,$h:expr) => {{
                self.$c.set_position($x, $y);
                self.$c.set_size(($w).max(1) as u32, ($h).max(1) as u32);
            }};
        }
        place!(caption, 12, 12, left - 100, 23);
        place!(web_btn, 12 + left - 100, 7, 100, 29);
        place!(search, 12, 42, left, 29);
        place!(chats, 12, 77, left, h - 251);
        place!(peers_label, 12, h - 169, left, 19);
        place!(peers, 12, h - 148, left, 168);
        place!(peer_dm, 12, h - 115, left, 28);
        place!(desk_btn, 12, h - 82, left, 31);
        place!(title, x, 15, right - 162, 24);
        place!(earlier, w - 164, 8, 72, 30);
        place!(newest, w - 86, 8, 74, 30);
        place!(history, x, 44, right, h - 214);
        place!(messages, x, h - 163, right - 108, 188);
        place!(inspect_btn, w - 113, h - 164, 101, 28);
        place!(files, x, h - 127, right - 108, 180);
        place!(save, w - 113, h - 128, 101, 28);
        place!(draft, x, h - 89, right - 164, 34);
        place!(attach, w - 169, h - 89, 58, 34);
        place!(send_btn, w - 105, h - 89, 93, 34);
        place!(status, 12, h - 39, w - 339, 34);
        place!(catalog_retry, w - 322, h - 41, 126, 30);
        place!(retry, w - 189, h - 41, 100, 30);
        place!(logout_btn, w - 82, h - 41, 70, 30);
    }
    fn file(
        &self,
        parent: &nwg::Window,
        action: nwg::FileDialogAction,
        title: &str,
    ) -> Option<PathBuf> {
        let mut d = nwg::FileDialog::default();
        if let Err(e) = nwg::FileDialog::builder()
            .title(title)
            .action(action)
            .build(&mut d)
        {
            nwg::modal_error_message(parent, "Файлы", &e.to_string());
            return None;
        }
        if !d.run(Some(parent)) {
            return None;
        }
        d.get_selected_item().ok().map(PathBuf::from)
    }
    fn certificate(&self) {
        if let Some(path) = self.file(
            &self.login,
            nwg::FileDialogAction::Open,
            "Выберите публичный ca.crt",
        ) {
            self.ca_name
                .set_text(&path.file_name().unwrap_or_default().to_string_lossy());
            self.ca.replace(Some(path));
        }
    }
    fn sign_in(&self) {
        if !self.enter.enabled() {
            return;
        }
        if self.nick.text().trim().is_empty() || self.password.text().is_empty() {
            self.login_status.set_text("Введите ник и пароль.");
            return;
        }
        self.enter.set_enabled(false);
        self.login_status.set_text("Подключение к серверу…");
        self.queue(Command::Login(Login {
            address: self.address.text(),
            nick: self.nick.text(),
            password: self.password.text(),
            ca: self.ca.borrow().clone(),
        }));
    }
    fn receive(&self) {
        self.apply_desk_focus();
        loop {
            let next = self.rx.borrow().as_ref().and_then(|r| r.try_recv().ok());
            let Some(event) = next else { break };
            match event {
                Update::Workspace(epoch, result) => self.desk_reply(epoch, result),
                Update::ResourcesChanged => self.desk_resources_changed(),
                Update::LoginError(e) => {
                    self.login_status.set_text(&e);
                    self.enter.set_enabled(true);
                }
                Update::Account(u, d, url) => {
                    self.change_view();
                    self.web_url.replace(Some(url));
                    crate::preferences::Preferences {
                        address: self.address.text(),
                        nickname: u.nickname.clone(),
                        ca_file: self.ca.borrow().clone(),
                    }
                    .save();
                    let nick = u.nickname.clone();
                    self.state.replace(View {
                        account: Some(u),
                        https_verified: true,
                        ..Default::default()
                    });
                    self.password.set_text("");
                    self.search.set_text("");
                    self.draft.set_text("");
                    self.history.set_text("");
                    self.window.set_text(&format!("Шифр-связь — {nick}"));
                    self.status.set_text("Подключаемся к чату…");
                    self.login.set_visible(false);
                    self.window.set_visible(true);
                    self.resize();
                    self.directory(d);
                }
                Update::Directory(d, scope) => {
                    self.invalidate();
                    if self.scope.get() != 0 {
                        self.scope.set(scope);
                    }
                    self.directory(d);
                    self.desk_invalidate();
                    self.open_created_if_visible();
                }
                Update::VisibleReadDone(ticket, result) => {
                    let refresh = result.as_ref().is_ok_and(|ids| {
                        self.panel
                            .borrow()
                            .as_ref()
                            .is_some_and(|p| ids.contains(&p.id))
                    });
                    self.receipts
                        .borrow_mut()
                        .finish(ticket, result, Instant::now());
                    if refresh {
                        self.refresh_inspection();
                    }
                }
                Update::DirectoryUnavailable => {
                    self.change_view();
                    self.state.borrow_mut().suspend_directory(self.draft.text());
                    self.desk_invalidate();
                    self.hide_panel();
                    self.draft.set_text("");
                    self.title.set_text("Каталог недоступен");
                    self.status
                        .set_text("Каталог недоступен. Нажмите «Обновить список».");
                    self.render();
                    self.filter();
                    self.controls();
                }
                Update::Snapshot(t, page, scope) => {
                    if self.state.borrow().target == t {
                        self.scope.set(scope);
                        self.state.borrow_mut().timeline.snapshot(page);
                        self.render();
                        self.controls();
                        self.refresh_inspection();
                    }
                }
                Update::ActivityChanged(ids) => {
                    let affected = self
                        .panel
                        .borrow()
                        .as_ref()
                        .is_some_and(|p| ids.contains(&p.id));
                    if affected {
                        self.refresh_inspection();
                    }
                }
                Update::Activity(t, id, result) => {
                    if self.state.borrow().target != t {
                        continue;
                    }
                    let mut panel = self.panel.borrow_mut();
                    let Some(p) = panel.as_mut().filter(|p| p.id == id) else {
                        continue;
                    };
                    p.busy = false;
                    match result {
                        Ok((a, d)) => {
                            self.activity_text.set_text(&d.describe(&a));
                            p.summary = Some(a);
                        }
                        Err(e) => {
                            self.activity_text.set_text(&e);
                            p.summary = None;
                        }
                    }
                    let again = std::mem::take(&mut p.dirty);
                    drop(panel);
                    self.activity_controls();
                    if again {
                        self.refresh_inspection();
                    }
                }
                Update::Connected => {
                    let mut s = self.state.borrow_mut();
                    s.connected = true;
                    s.https_verified = true;
                    if let Some(u) = &s.account {
                        self.window
                            .set_text(&format!("Шифр-связь — {}", u.nickname));
                    }
                    drop(s);
                    self.status.set_text("В сети");
                    self.controls();
                    self.open_created_if_visible();
                }
                Update::CheckingSession => {
                    self.close_desk();
                    self.change_view();
                    self.hide_panel();
                    self.state
                        .borrow_mut()
                        .begin_session_check(self.draft.text());
                    self.draft.set_text("");
                    self.search.set_text("");
                    self.title.set_text("");
                    self.window.set_text("Шифр-связь — Чаты");
                    self.status.set_text("Проверяем сессию…");
                    self.render();
                    self.filter();
                    self.controls();
                }
                Update::Disconnected(e) => {
                    let mut s = self.state.borrow_mut();
                    s.https_verified = true; // /api/auth/me confirmed this exact account and role.
                    if let Some(u) = &s.account {
                        self.window
                            .set_text(&format!("Шифр-связь — {}", u.nickname));
                    }
                    drop(s);
                    self.status.set_text(&e);
                    self.controls();
                }
                Update::LoggedOut => {
                    self.close_desk();
                    self.created_room.take();
                    self.change_view();
                    self.hide_panel();
                    self.web_url.take();
                    self.state.replace(View::default());
                    self.draft.set_text("");
                    self.password.set_text("");
                    self.search.set_text("");
                    self.title.set_text("");
                    self.status.set_text("");
                    self.window.set_text("Шифр-связь — Чаты");
                    self.render();
                    self.filter();
                    self.controls();
                    self.window.set_visible(false);
                    self.enter.set_enabled(true);
                    self.login_status.set_text("Вы вышли из аккаунта.");
                    self.login.set_visible(true);
                    self.password.set_focus();
                }
                Update::History(t, before, page) => {
                    if self.state.borrow().target == t {
                        self.state.borrow_mut().timeline.page(page, before);
                        self.render();
                        self.controls();
                    }
                }
                Update::Presence(t, p) => {
                    let mut s = self.state.borrow_mut();
                    if s.connected && s.target == t && s.directory.room(&t).is_some() {
                        s.joined = p.joined;
                        s.peers = p.peers.into_iter().collect();
                        drop(s);
                        self.controls();
                    }
                }
                Update::Participant(room, nick) => {
                    let mut s = self.state.borrow_mut();
                    if s.connected
                        && s.joined
                        && !s.pending
                        && s.target == room
                        && s.peers.contains(&nick)
                    {
                        if !s.directory.contains(&nick) {
                            s.directory.conversations.push(nick.clone());
                        }
                        drop(s);
                        self.open(nick);
                    }
                }
                Update::Chat(t, m) => {
                    let active = self.state.borrow().target == t;
                    if active {
                        let past = self.state.borrow().timeline.browsing_past;
                        self.state.borrow_mut().timeline.live(m);
                        if past {
                            self.status
                                .set_text("Есть новые сообщения. Нажмите «К новым».");
                        } else {
                            self.render();
                        }
                    } else {
                        let mut s = self.state.borrow_mut();
                        if !s.directory.contains(&t) {
                            if t.starts_with('#') {
                                continue;
                            }
                            s.directory.conversations.push(t.clone());
                        }
                        *s.unseen.entry(t).or_default() += 1;
                        drop(s);
                        self.filter();
                    }
                }
                Update::Sent(t, text) => {
                    self.state.borrow_mut().pending = false;
                    if self.state.borrow().target == t
                        && text.as_deref() == Some(&self.draft.text())
                    {
                        self.draft.set_text("");
                    }
                    self.status.set_text("Принято сервером");
                    self.controls();
                    self.draft.set_focus();
                    self.open_created_if_visible();
                }
                Update::SendError(e) => {
                    self.state.borrow_mut().pending = false;
                    self.status.set_text(&e);
                    self.controls();
                    self.open_created_if_visible();
                }
                Update::Status(e) => {
                    self.status.set_text(&e);
                }
            }
        }
    }
    fn directory(&self, d: Directory) {
        let mut s = self.state.borrow_mut();
        let removed = s.replace_directory(d);
        let first = s
            .target
            .is_empty()
            .then(|| {
                s.directory
                    .rows(&s.account.as_ref()?.nickname, "")
                    .into_iter()
                    .find_map(|(key, _)| key)
            })
            .flatten();
        let name = s.title();
        drop(s);
        if removed {
            self.change_view();
            self.hide_panel();
            self.draft.set_text("");
            self.render();
        }
        self.title.set_text(&name);
        self.filter();
        self.controls();
        if self.created_room.borrow().is_none()
            && let Some(t) = first
        {
            self.open(t);
        }
    }
    fn filter(&self) {
        if self.filtering.replace(true) {
            return;
        }
        let query = self.search.text().to_lowercase();
        let mut s = self.state.borrow_mut();
        let mut keys = Vec::new();
        let mut labels = Vec::new();
        let me = s
            .account
            .as_ref()
            .map(|u| u.nickname.as_str())
            .unwrap_or("");
        for (key, name) in s.directory.rows(me, &query) {
            let n = key
                .as_ref()
                .and_then(|k| s.unseen.get(k))
                .copied()
                .unwrap_or(0);
            labels.push(if key.is_none() {
                format!("— {name} —")
            } else if n > 0 {
                format!("  {name}  ({n})")
            } else {
                format!("  {name}")
            });
            keys.push(key);
        }
        let i = keys.iter().position(|k| k.as_deref() == Some(&s.target));
        s.shown = keys;
        drop(s);
        self.chats.set_collection(labels);
        self.chats.set_selection(i);
        self.filtering.set(false);
    }
    fn select(&self) {
        if self.filtering.get() {
            return;
        }
        let t = self
            .chats
            .selection()
            .and_then(|i| self.state.borrow().shown.get(i).cloned().flatten());
        if let Some(t) = t {
            self.open(t);
        } else {
            self.filter(); // A group heading is not a conversation.
        }
    }
    fn open(&self, t: String) {
        let mut s = self.state.borrow_mut();
        if s.target == t || !s.directory.contains(&t) {
            return;
        }
        self.change_view();
        let old = s.target.clone();
        if !old.is_empty() {
            s.drafts.insert(old, self.draft.text());
        }
        s.target = t.clone();
        s.unseen.remove(&t);
        s.timeline = Timeline::default();
        s.joined = false;
        s.peers.clear();
        let draft = s.drafts.remove(&t).unwrap_or_default();
        let name = s.title();
        drop(s);
        self.hide_panel();
        self.title.set_text(&name);
        self.draft.set_text(&draft);
        self.render();
        self.filter();
        self.controls();
        self.queue(Command::Select(t));
    }
    fn pick_participant(&self) {
        let s = self.state.borrow();
        if s.connected
            && s.joined
            && !s.pending
            && let Some(nick) = self.peers.selection_string()
            && s.peers.contains(&nick)
        {
            self.queue(Command::PickParticipant(s.target.clone(), nick));
        }
    }
    fn controls(&self) {
        let s = self.state.borrow();
        if self.peers.collection().as_slice() != s.peers.as_slice() {
            let selected = self.peers.selection_string();
            let next = s
                .peers
                .iter()
                .position(|v| Some(v) == selected.as_ref())
                .or((!s.peers.is_empty()).then_some(0));
            self.peers.set_collection(s.peers.clone());
            self.peers.set_selection(next);
        }
        let can_pick = s.connected && s.joined && !s.pending && !s.peers.is_empty();
        self.peers.set_enabled(can_pick);
        self.peer_dm.set_enabled(can_pick);
        let online = s.connected && !s.target.is_empty();
        let permitted = s.may_post();
        let can = online && (!s.target.starts_with('#') || s.joined) && !s.pending && permitted;
        self.draft.set_enabled(can);
        self.draft.set_placeholder_text(Some(if permitted {
            "Сообщение"
        } else {
            "Только для чтения"
        }));
        self.attach.set_enabled(can);
        self.send_btn.set_enabled(can);
        self.chats.set_enabled(!s.pending);
        self.desk_btn.set_enabled(s.workspace_available());
        self.catalog_retry.set_enabled(s.workspace_available());
        self.web_btn.set_enabled(s.https_verified);
        self.retry.set_enabled(s.https_verified && !s.connected);
        self.earlier
            .set_enabled(online && s.timeline.older.is_some());
        self.newest.set_enabled(online);
        self.inspect_btn
            .set_enabled(online && !s.timeline.messages.is_empty());
        self.save.set_enabled(online && !s.attachments.is_empty());
    }
    fn render(&self) {
        self.invalidate();
        let mut s = self.state.borrow_mut();
        let me = s
            .account
            .as_ref()
            .map(|u| u.nickname.as_str())
            .unwrap_or_default();
        let transcript = Transcript::render(s.timeline.messages.values(), me);
        self.receipts
            .borrow_mut()
            .retain(|id| s.timeline.messages.contains_key(&id));
        let mut files = Vec::new();
        for m in s.timeline.messages.values() {
            if let Some(f) = &m.attachment {
                files.push(f.clone());
            }
        }
        let old = self
            .files
            .selection()
            .and_then(|i| s.attachments.get(i))
            .map(|a| a.id.clone());
        let i = old
            .and_then(|id| files.iter().position(|a| a.id == id))
            .or_else(|| (!files.is_empty()).then_some(0));
        self.files
            .set_collection(files.iter().map(|f| f.name.clone()).collect());
        self.files.set_selection(i);
        s.attachments = files;
        let selected = self.selected_message();
        let choices: Vec<_> = s
            .timeline
            .messages
            .values()
            .rev()
            .map(|m| MessageChoice {
                id: m.id,
                label: format!(
                    "#{} · {}: {}",
                    m.id,
                    m.from,
                    m.text.chars().take(55).collect::<String>()
                ),
            })
            .collect();
        let i = choices
            .iter()
            .position(|c| Some(c.id) == selected)
            .or_else(|| (!choices.is_empty()).then_some(0));
        self.messages.set_collection(choices);
        self.messages.set_selection(i);
        self.inspect_btn.set_enabled(s.connected && i.is_some());
        let evicted = self
            .panel
            .borrow()
            .as_ref()
            .is_some_and(|p| !s.timeline.messages.contains_key(&p.id));
        if evicted {
            self.hide_panel();
        }
        if !evicted
            && let Some(p) = self.panel.borrow_mut().as_mut()
            && let Some(m) = s.timeline.messages.get(&p.id)
        {
            let me = s
                .account
                .as_ref()
                .map(|u| u.nickname.as_str())
                .unwrap_or_default();
            p.map = Self::show_transcript(
                &self.inspected_message,
                &self.panel_revision,
                Transcript::render([m], me),
            );
        }
        self.display_map.replace(Self::show_transcript(
            &self.history,
            &self.main_revision,
            transcript,
        ));
        if !s.timeline.browsing_past {
            self.history.scroll_lastline();
        }
        self.save
            .set_enabled(s.connected && !s.attachments.is_empty());
    }
    fn show_transcript(edit: &nwg::TextBox, revision: &AtomicU64, doc: Transcript) -> DisplayMap {
        edit.set_text(&doc.text);
        let exact = edit.text() == doc.text;
        if !exact {
            record(Stage::Ui, Code::MapText);
        }
        doc.bind(revision.load(Ordering::Acquire), exact)
    }
    fn selected_message(&self) -> Option<i64> {
        self.messages
            .selection()
            .and_then(|i| self.messages.collection().get(i).map(|c| c.id))
    }
    fn inspect(&self) {
        let Some(id) = self.selected_message() else {
            return;
        };
        let s = self.state.borrow();
        let Some(m) = s
            .timeline
            .messages
            .get(&id)
            .filter(|_| s.connected && (1..=crate::receipts::MAX_ID).contains(&id))
        else {
            return;
        };
        let text = Transcript::render(
            [m],
            s.account
                .as_ref()
                .map(|u| u.nickname.as_str())
                .unwrap_or_default(),
        );
        drop(s);
        self.hide_panel();
        let map = Self::show_transcript(&self.inspected_message, &self.panel_revision, text);
        self.activity_text.set_text("Загрузка…");
        self.panel.replace(Some(Inspection {
            id,
            map,
            open: Arc::new(AtomicBool::new(true)),
            summary: None,
            busy: false,
            dirty: false,
        }));
        self.inspector.set_visible(true);
        self.refresh_inspection();
    }
    fn close_panel(&self, data: &nwg::EventData) {
        if let nwg::EventData::OnWindowClose(close) = data {
            close.close(false);
        }
        self.hide_panel();
    }
    fn hide_panel(&self) {
        self.invalidate();
        if let Some(p) = self.panel.take() {
            p.open.store(false, Ordering::Release);
        }
        self.inspector.set_visible(false);
        self.inspected_message.set_text("");
        self.activity_text.set_text("");
    }
    fn refresh_inspection(&self) {
        let mut panel = self.panel.borrow_mut();
        let Some(p) = panel.as_mut() else { return };
        if p.busy {
            p.dirty = true;
            return;
        }
        drop(panel);
        self.activity_action(Action::Inspect);
    }
    fn activity_action(&self, action: Action) {
        let s = self.state.borrow();
        let mut panel = self.panel.borrow_mut();
        let Some(p) = panel.as_mut() else { return };
        if !s.connected || p.busy || !s.timeline.messages.contains_key(&p.id) {
            return;
        }
        p.busy = true;
        let (target, id) = (s.target.clone(), p.id);
        drop(panel);
        drop(s);
        self.activity_controls();
        self.queue(Command::Activity(target, id, action));
    }
    fn activity_controls(&self) {
        let panel = self.panel.borrow();
        let s = self.state.borrow();
        let p = panel.as_ref().filter(|p| !p.busy && s.connected);
        let a = p.and_then(|p| p.summary.as_ref());
        let can_read = a.is_some_and(|a| {
            s.account
                .as_ref()
                .zip(s.timeline.messages.get(&a.id))
                .is_some_and(|(u, m)| !a.read_by_me && u.nickname != m.from)
        });
        self.read_btn.set_enabled(can_read);
        self.read_btn.set_text(if a.is_some_and(|a| a.read_by_me) {
            "Уже прочитано"
        } else {
            "Отметить прочитанным"
        });
        let desired = self
            .emoji
            .selection()
            .and_then(|i| EMOJI.get(i))
            .and_then(|e| a?.desired_reaction(e));
        self.react_btn.set_enabled(desired.is_some());
        self.react_btn.set_text(if desired == Some(false) {
            "Снять реакцию"
        } else {
            "Добавить реакцию"
        });
        self.refresh_btn.set_enabled(p.is_some());
    }
    fn react(&self) {
        let Some(&emoji) = self.emoji.selection().and_then(|i| EMOJI.get(i)) else {
            return;
        };
        let desired = self
            .panel
            .borrow()
            .as_ref()
            .and_then(|p| p.summary.as_ref()?.desired_reaction(emoji));
        if let Some(active) = desired {
            self.activity_action(Action::React(emoji, active));
        }
    }
    fn mark_read(&self) {
        let panel = self.panel.borrow();
        let Some(p) = panel.as_ref() else { return };
        let Some(a) = p.summary.as_ref() else { return };
        let (Some(owner), Some(window), Some(body)) = (
            self.window.handle.hwnd(),
            self.inspector.handle.hwnd(),
            self.inspected_message.handle.hwnd(),
        ) else {
            return;
        };
        // HWND values are opaque, not Rust-owned pointers. Recheck them on both the
        // UI thread and the worker; never move GUI controls across threads.
        let (owner, window, body) = (owner as usize, window as usize, body as usize);
        let open = p.open.clone();
        let visible = move || {
            use winapi::um::winuser::{GetForegroundWindow, IsIconic, IsWindowVisible};
            open.load(Ordering::Acquire)
                && unsafe {
                    GetForegroundWindow() as usize == window
                        && IsIconic(owner as _) == 0
                        && IsIconic(window as _) == 0
                        && IsWindowVisible(owner as _) != 0
                        && IsWindowVisible(window as _) != 0
                        && IsWindowVisible(body as _) != 0
                }
        };
        let s = self.state.borrow();
        let Some((u, m)) = s.account.as_ref().zip(s.timeline.messages.get(&p.id)) else {
            return;
        };
        if a.read_on_click(m.id, &m.from, &u.nickname, visible())
            .is_none()
        {
            return;
        }
        drop(s);
        drop(panel);
        self.activity_action(Action::Read(Box::new(visible)));
    }
    fn open_web(&self) {
        let Some(url) = self.web_url.borrow().clone() else {
            return;
        };
        if !self.launch_url(&url) {
            self.status.set_text(&format!("Откройте в браузере: {url}"));
        }
    }
    fn launch_url(&self, url: &reqwest::Url) -> bool {
        use winapi::um::{shellapi::ShellExecuteW, winuser::SW_SHOWNORMAL};
        // Callers supply only the authenticated HTTPS origin or an explicitly selected safe http(s) resource.
        let wide: Vec<u16> = url.as_str().encode_utf16().chain([0]).collect();
        let open: Vec<u16> = "open".encode_utf16().chain([0]).collect();
        let result = unsafe {
            ShellExecuteW(
                self.window.handle.hwnd().unwrap_or(std::ptr::null_mut()),
                open.as_ptr(),
                wide.as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                SW_SHOWNORMAL,
            )
        };
        result as isize > 32
    }
    fn send(&self) {
        if !self.send_btn.enabled() {
            return;
        }
        let text = self.draft.text();
        if !valid_text(&text) {
            self.status
                .set_text("Введите текст в одну строку, до 350 байт.");
            return;
        }
        let t = self.state.borrow().target.clone();
        self.state.borrow_mut().pending = true;
        self.controls();
        self.status.set_text("Отправка…");
        self.queue(Command::Send(t, text));
    }
    fn attach(&self) {
        if !self.attach.enabled() {
            return;
        }
        let t = self.state.borrow().target.clone();
        if let Some(path) = self.file(
            &self.window,
            nwg::FileDialogAction::Open,
            "Отправить документ до 10 МиБ",
        ) {
            if !self.attach.enabled() || self.state.borrow().target != t {
                return;
            }
            self.state.borrow_mut().pending = true;
            self.controls();
            self.status.set_text("Отправляем документ…");
            self.queue(Command::Upload(t, path));
        }
    }
    fn save_file(&self) {
        let f = self
            .files
            .selection()
            .and_then(|i| self.state.borrow().attachments.get(i).cloned());
        if let Some(f) = f
            && let Some(p) = self.file(
                &self.window,
                nwg::FileDialogAction::Save,
                &format!("Сохранить {}", f.name),
            )
        {
            self.queue(Command::Download(f.id, p));
        }
    }
    fn older(&self) {
        let s = self.state.borrow();
        if let Some(id) = s.timeline.older {
            self.queue(Command::History(s.target.clone(), Some(id)));
        }
    }
    fn latest(&self) {
        self.queue(Command::History(self.state.borrow().target.clone(), None));
    }
    fn open_created_if_visible(&self) {
        let target = self
            .state
            .borrow()
            .take_confirmed_room(&mut self.created_room.borrow_mut());
        if let Some(t) = target {
            self.close_desk();
            self.open(t);
        } else if self.created_room.borrow().is_some() {
            self.status
                .set_text("Комната создана. Нажмите «Обновить список» для перехода.");
        }
    }
    fn retry_catalog(&self) {
        if self.state.borrow().workspace_available() {
            self.status.set_text("Обновляем каталог…");
            self.queue(Command::RefreshCatalog);
        }
    }
    fn reconnect(&self) {
        self.retry.set_enabled(false);
        self.status.set_text("Подключаемся…");
        self.queue(Command::Reconnect);
    }
    fn logout(&self) {
        self.close_desk();
        self.created_room.take();
        self.change_view();
        self.hide_panel();
        self.queue(Command::Logout);
    }
}

pub fn run() {
    if let Err(e) = nwg::init() {
        eprintln!("{e}");
        return;
    }
    let _ = nwg::Font::set_global_family("Segoe UI");
    match App::build_ui(Default::default()) {
        Ok(app) => {
            let app = Rc::new(app);
            let weak = Rc::downgrade(&app);
            let mut guards = Vec::new();
            for handle in [&app.desk_window.handle, &app.edit_window.handle] {
                let weak = Rc::downgrade(&app);
                let watch = nwg::bind_raw_event_handler(handle, 0x5D351, move |_, msg, w, l| {
                    if let Some(app) = weak.upgrade() {
                        app.watch_desk_focus(msg, w, l);
                    }
                    None
                });
                match watch {
                    Ok(h) => guards.push(h),
                    Err(_) => {
                        nwg::error_message(
                            "Шифр-связь",
                            "Не удалось отслеживать доступ к рабочему пространству.",
                        );
                        return;
                    }
                }
            }
            // Install all lifetime/scroll/text invalidators or leave automatic receipts off.
            let notifications = (|| {
                let watches = [
                    (
                        &app.window.handle,
                        None,
                        Some(app.history.handle.hwnd().ok_or(Code::Handle)?),
                    ),
                    (
                        &app.inspector.handle,
                        None,
                        Some(app.inspected_message.handle.hwnd().ok_or(Code::Handle)?),
                    ),
                    (&app.history.handle, Some(app.main_revision.clone()), None),
                    (
                        &app.inspected_message.handle,
                        Some(app.panel_revision.clone()),
                        None,
                    ),
                ];
                for (handle, revision, child) in watches {
                    guards.push(
                        viewport::watch(handle, app.epoch.clone(), revision, child)
                            .map_err(|_| Code::Watch)?,
                    );
                    if !nwg::has_raw_handler(handle, viewport::WATCH_ID) {
                        return Err(Code::Watch);
                    }
                }
                guards.push(
                    viewport::timer(&app.login.handle, move || {
                        if let Some(app) = weak.upgrade() {
                            app.receipt_tick();
                        }
                    })
                    .map_err(|_| Code::TimerHook)?,
                );
                if !nwg::has_raw_handler(&app.login.handle, viewport::WATCH_ID) {
                    return Err(Code::TimerHook);
                }
                viewport::Notifications::start(
                    app.window.handle.hwnd().ok_or(Code::Handle)?,
                    app.login.handle.hwnd().ok_or(Code::Handle)?,
                )
            })();
            record(
                Stage::Setup,
                notifications.as_ref().err().copied().unwrap_or(Code::Ready),
            );
            app.start();
            nwg::dispatch_thread_events();
            app.change_view();
            drop(notifications);
            for h in guards.into_iter().rev() {
                let _ = nwg::unbind_raw_event_handler(&h);
            }
        }
        Err(e) => {
            nwg::error_message("Шифр-связь", &e.to_string());
        }
    }
}
