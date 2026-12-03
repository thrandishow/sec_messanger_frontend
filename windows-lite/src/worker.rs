use crate::{
    activity::{Activity, ActivityDetail},
    api::{Login, Session, Socket},
    model::*,
    qa_receipts::{Code, Stage, record},
};
use anyhow::{Result, anyhow, bail, ensure};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::{path::PathBuf, time::Duration};
use tokio::{
    sync::mpsc::UnboundedReceiver,
    time::{Instant, timeout},
};
use tokio_tungstenite::tungstenite::Message;

#[cfg(test)]
#[path = "worker_tests.rs"]
mod tests;

pub enum Command {
    Login(Login),
    Select(String),
    History(String, Option<i64>),
    Send(String, String),
    Upload(String, PathBuf),
    Download(String, PathBuf),
    Activity(String, i64, Action),
    VisibleRead(String, u64, u64, Box<dyn FnOnce() -> Vec<i64> + Send>),
    Reconnect,
    Logout,
}
pub enum Action {
    Inspect,
    // Recheck the exact visible inspector at dispatch time, after any queued network work.
    Read(Box<dyn FnOnce() -> bool + Send>),
    React(&'static str, bool),
}
pub enum Event {
    LoginError(String),
    Account(User, Directory, reqwest::Url),
    Directory(Directory, u64),
    DirectoryUnavailable,
    Snapshot(String, Page, u64),
    ActivityChanged(Vec<i64>),
    VisibleReadDone(u64, Result<Vec<i64>, String>),
    Activity(String, i64, Result<(Activity, ActivityDetail), String>),
    Connected,
    Disconnected(String),
    LoggedOut,
    History(String, Option<i64>, Page),
    Chat(String, Letter),
    Joined(String),
    Sent(String, Option<String>),
    SendError(String),
    Status(String),
}
struct Pending {
    target: String,
    text: String,
    draft: Option<String>,
    deadline: Instant,
}

async fn write(socket: &mut Socket, value: Value) -> Result<()> {
    timeout(
        Duration::from_secs(6),
        socket.send(Message::Text(value.to_string().into())),
    )
    .await??;
    Ok(())
}
fn detail(e: impl std::fmt::Display) -> String {
    format!("{e:#}")
}

pub async fn run(mut input: UnboundedReceiver<Command>, notify: impl Fn(Event)) {
    while let Some(command) = input.recv().await {
        let Command::Login(login) = command else {
            if let Command::VisibleRead(_, _, ticket, _) = command {
                record(Stage::Worker, Code::Offline);
                notify(Event::VisibleReadDone(ticket, Ok(Vec::new())))
            }
            continue;
        };
        let session = match Session::login(login).await {
            Ok(s) => s,
            Err(e) => {
                notify(Event::LoginError(detail(e)));
                continue;
            }
        };
        let mut directory = match session.directory().await {
            Ok(d) => d,
            Err(e) => {
                let _ = session.logout().await;
                notify(Event::LoginError(detail(e)));
                continue;
            }
        };
        notify(Event::Account(
            session.user.clone(),
            directory.clone(),
            session.web_url().clone(),
        ));
        let mut target = String::new();
        loop {
            let outcome = match session.socket().await {
                Ok(mut stream) => {
                    online(
                        &session,
                        &mut stream,
                        &mut target,
                        &mut directory,
                        &mut input,
                        &notify,
                    )
                    .await
                }
                Err(e) => Err(e),
            };
            match outcome {
                Ok(Exit::Logout) => break,
                Ok(Exit::Closed) => return,
                Ok(Exit::ResetSubscription) => {
                    notify(Event::Disconnected(
                        "Права изменились. Восстанавливаем подписку…".into(),
                    ));
                    continue; // One new socket, no replay of messages, uploads or read receipts.
                }
                Err(e) => notify(Event::Disconnected(detail(e))),
            }
            // An explicit reconnect avoids repeated login attempts when the account is
            // already online on another device, and never replays an unconfirmed send.
            let mut again = false;
            while let Some(cmd) = input.recv().await {
                match cmd {
                    Command::Reconnect => {
                        again = true;
                        break;
                    }
                    Command::Logout => match session.logout().await {
                        Ok(()) => {
                            notify(Event::LoggedOut);
                            break;
                        }
                        Err(e) => notify(Event::Status(detail(e))),
                    },
                    Command::Select(t) => target = t,
                    Command::VisibleRead(_, _, ticket, _) => {
                        record(Stage::Worker, Code::Offline);
                        notify(Event::VisibleReadDone(ticket, Ok(Vec::new())))
                    }
                    Command::Send(..) | Command::Upload(..) => {
                        notify(Event::SendError("Нет подключения. Текст сохранён.".into()))
                    }
                    _ => {}
                }
            }
            if !again {
                break;
            }
        }
    }
}
enum Exit {
    Logout,
    Closed,
    ResetSubscription,
}
async fn online(
    s: &Session,
    ws: &mut Socket,
    target: &mut String,
    directory: &mut Directory,
    input: &mut UnboundedReceiver<Command>,
    note: &impl Fn(Event),
) -> Result<Exit> {
    // A queued command must not survive a reconnect, re-login or ACL/snapshot refresh.
    static NEXT_SCOPE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let mut scope = 0;
    // IDs only, never another copy of a conversation. A positive integer alone is not provenance.
    let mut delivered = Delivered::default();
    let mut ready = false;
    let mut revoked_part: Option<String> = None;
    let mut pending: Option<Pending> = None;
    let mut heartbeat = tokio::time::interval_at(
        Instant::now() + Duration::from_secs(25),
        Duration::from_secs(25),
    );
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let handshake = Instant::now() + Duration::from_secs(12);
    loop {
        let deadline = pending.as_ref().map(|p| p.deadline);
        tokio::select! {
            _=tokio::time::sleep_until(handshake), if !ready=>bail!("Сервер не подтвердил подключение."),
            _=async { if let Some(at)=deadline {tokio::time::sleep_until(at).await} else {std::future::pending::<()>().await} }=>{
                bail!("{}",readable_error("MESSAGE_TIMEOUT"));
            }
            _=heartbeat.tick()=>{write(ws,json!({"type":"ping"})).await?;}
            frame=ws.next()=>{
                let frame=frame.ok_or_else(||anyhow!("Соединение закрыто. Нажмите «Подключить»."))??;
                let raw=match frame {
                    Message::Text(v)=>v, Message::Close(_)=>bail!("Соединение закрыто. Нажмите «Подключить»."),
                    Message::Ping(_)=>{ws.flush().await?;continue;}, _=>continue,
                };
                let v:Value=serde_json::from_str(&raw)?;
                match v["type"].as_str() {
                    Some("ready")=>{
                        ensure!(v["nickname"].as_str()==Some(&s.user.nickname),"Сервер вернул другой аккаунт.");
                        scope=NEXT_SCOPE.fetch_add(1,std::sync::atomic::Ordering::Relaxed);
                        refresh_directory(s, directory, target, 0,note).await?;
                        ready=true; note(Event::Connected);
                        if target.starts_with('#') {write(ws,json!({"type":"join","channel":target})).await?;}
                        if !target.is_empty(){fetch_snapshot(s,target,scope,&mut delivered,note).await;}
                    }
                    Some("join") if v["nickname"].as_str()==Some(&s.user.nickname)=>{
                        if let Some(room)=v["channel"].as_str(){note(Event::Joined(room.into()));}
                    }
                    Some("part") if v["nickname"].as_str() == Some(&s.user.nickname) => {
                        if revoked_part.as_deref() == v["channel"].as_str() { revoked_part = None; }
                    }
                    Some(kind @ ("directory_changed" | "resync")) if ready => {
                        scope=NEXT_SCOPE.fetch_add(1,std::sync::atomic::Ordering::Relaxed);
                        let removed = refresh_directory(s, directory, target,if kind=="resync" {0} else {scope},note).await?;
                        if let Some(old) = removed {
                            delivered.0.clear();
                            if old.starts_with('#') {
                                write(ws, json!({"type":"part","channel":old})).await?;
                                revoked_part = Some(old);
                            }
                            if pending.take().is_some() { note(Event::SendError(readable_error("FORBIDDEN"))); }
                        }
                        if kind == "resync" && !target.is_empty() { fetch_snapshot(s, target, scope,&mut delivered, note).await; }
                    }
                    Some("activity_changed") if ready => {
                        if let Some(ids) = v["ids"].as_array() {
                            let ids = ids.iter().filter_map(Value::as_i64).filter(|id| *id > 0).collect();
                            note(Event::ActivityChanged(ids));
                        }
                    }
                    Some("message")=>{
                        let dest=v["target"].as_str().ok_or_else(||anyhow!("Сервер не указал адресата."))?.to_owned();
                        let m:Letter=serde_json::from_value(v)?;
                        let own=m.from==s.user.nickname;
                        let key=if dest.starts_with('#') {
                            if !directory.contains(&dest) || dest != *target { continue; }
                            dest
                        } else if own { dest } else if dest == s.user.nickname { m.from.clone() } else { continue };
                        if !directory.contains(&key) { directory.conversations.push(key.clone()); }
                        if own && pending.as_ref().is_some_and(|p|p.target==key && p.text==m.text)
                            && let Some(p)=pending.take() { note(Event::Sent(key.clone(),p.draft)); }
                        if key==*target {delivered.record(&m,&s.user.nickname);}
                        note(Event::Chat(key,m));
                    }
                    Some("error")=>{
                        if revoked_part.is_some() && v["code"] == "FORBIDDEN" {
                            // Older servers authorize PART like JOIN. Release that broker slot by
                            // closing the socket; an unrelated refusal is never permission to join.
                            let _ = ws.close(None).await;
                            return Ok(Exit::ResetSubscription);
                        }
                        let msg=readable_error(v["code"].as_str().unwrap_or("UNKNOWN"));
                        if pending.take().is_some(){note(Event::SendError(msg));}else{note(Event::Status(msg));}
                    }
                    _=>{}
                }
            }
            cmd=input.recv()=>{
                let Some(cmd)=cmd else{return Ok(Exit::Closed)};
                match cmd {
                    Command::Select(new)=>{
                        if !directory.contains(&new) { continue; }
                        if *target!=new && ready && target.starts_with('#'){write(ws,json!({"type":"part","channel":target})).await?;}
                        let changed=*target!=new;*target=new; delivered.0.clear();
                        if ready {
                            if changed && target.starts_with('#'){write(ws,json!({"type":"join","channel":target})).await?;}
                            scope=NEXT_SCOPE.fetch_add(1,std::sync::atomic::Ordering::Relaxed);
                            fetch_snapshot(s,target,scope,&mut delivered,note).await;
                        }
                    }
                    Command::History(t,before)=>{if ready && t==*target && directory.contains(&t) {if before.is_some(){fetch_history(s,&t,before,&mut delivered,note).await;}else{fetch_snapshot(s,&t,scope,&mut delivered,note).await;}}}
                    Command::Send(t,text)=>{
                        if !directory.may_post(&t,&s.user) {note(Event::SendError(readable_error("FORBIDDEN")));continue;}
                        if !ready || t!=*target || pending.is_some() || !valid_text(&text){note(Event::SendError("Сообщение не отправлено. Проверьте соединение и текст (до 350 байт).".into()));continue;}
                        write(ws,json!({"type":"message","target":t,"text":text})).await?;
                        pending=Some(Pending{target:t,text:text.clone(),draft:Some(text),deadline:Instant::now()+Duration::from_secs(15)});
                    }
                    Command::Upload(t,path)=>{
                        if !directory.may_post(&t,&s.user) {note(Event::SendError(readable_error("FORBIDDEN")));continue;}
                        if !ready || t!=*target || pending.is_some(){note(Event::SendError("Дождитесь подключения и подтверждения отправки.".into()));continue;}
                        match s.upload(&t,&path).await {
                            Ok(file)=>{
                                let text=format!("Документ: {}",file.name.chars().take(60).collect::<String>());
                                write(ws,json!({"type":"message","target":t,"text":text,"attachmentId":file.id})).await?;
                                pending=Some(Pending{target:t,text,draft:None,deadline:Instant::now()+Duration::from_secs(15)});
                            }
                            Err(e)=>note(Event::SendError(detail(e))),
                        }
                    }
                    Command::Download(id,path)=>match s.download(&id,&path).await {
                        Ok(())=>note(Event::Status("Файл сохранён.".into())),Err(e)=>note(Event::Status(detail(e))),
                    },
                    Command::Logout=>{
                        match s.logout().await {
                            Ok(())=>{let _=ws.close(None).await;note(Event::LoggedOut);return Ok(Exit::Logout);}
                            Err(e)=>note(Event::Status(detail(e))),
                        }
                    }
                    Command::VisibleRead(t,observed_scope,ticket,verify)=>{
                        let ids = if !ready || observed_scope != scope || t != *target {
                            record(Stage::Worker, Code::Scope);
                            Vec::new()
                        } else if !directory.contains(&t) {
                            record(Stage::Worker, Code::Directory);
                            Vec::new()
                        } else { verify() };
                        let result = if !delivered.admits(&ids) {
                            if !ids.is_empty() { record(Stage::Worker, Code::Delivered); }
                            Ok(Vec::new())
                        } else {
                            record(Stage::Worker, Code::Submit);
                            let reply = s.mark_visible(&ids).await;
                            record(Stage::Worker, if reply.is_ok() { Code::Submitted } else { Code::SubmitFailed });
                            reply.map(|()| ids).map_err(detail)
                        };
                        note(Event::VisibleReadDone(ticket,result));
                    }
                    Command::Activity(t,id,action)=>{
                        if !ready || t!=*target || id<=0 || !directory.contains(&t) {continue;}
                        let result = message_activity(s,id,action).await.map_err(detail);
                        note(Event::Activity(t,id,result));
                    }
                    Command::Login(_)|Command::Reconnect=>{}
                }
            }
        }
    }
}
async fn refresh_directory(
    s: &Session,
    directory: &mut Directory,
    target: &mut String,
    scope: u64,
    note: &impl Fn(Event),
) -> Result<Option<String>> {
    *directory = match s.directory().await {
        Ok(next) => next,
        Err(e) => {
            *directory = Directory::default();
            target.clear();
            note(Event::DirectoryUnavailable);
            return Err(e);
        }
    };
    let removed =
        (!target.is_empty() && !directory.contains(target)).then(|| std::mem::take(target));
    note(Event::Directory(directory.clone(), scope));
    Ok(removed)
}
async fn message_activity(
    s: &Session,
    id: i64,
    action: Action,
) -> Result<(Activity, ActivityDetail)> {
    match action {
        Action::Inspect => {}
        Action::Read(still_visible) => {
            if still_visible() {
                s.mark_read(id).await?;
            }
        }
        Action::React(emoji, active) => s.set_reaction(id, emoji, active).await?,
    }
    tokio::try_join!(s.activity(id), s.activity_detail(id))
}
#[derive(Default)]
struct Delivered(std::collections::BTreeSet<i64>);
impl Delivered {
    fn record(&mut self, m: &Letter, me: &str) {
        if m.from.trim().is_empty()
            || m.from.eq_ignore_ascii_case(me)
            || !(1..=crate::receipts::MAX_ID).contains(&m.id)
        {
            self.0.remove(&m.id);
            return;
        }
        self.0.insert(m.id);
        if self.0.len() > 100 {
            self.0.pop_first();
        }
    }
    fn replace(&mut self, page: &Page, me: &str) {
        self.0.clear();
        for m in &page.messages {
            self.record(m, me);
        }
    }
    fn admits(&self, ids: &[i64]) -> bool {
        crate::receipts::valid_batch(ids) && ids.iter().all(|id| self.0.contains(id))
    }
}
async fn fetch_snapshot(
    s: &Session,
    t: &str,
    scope: u64,
    delivered: &mut Delivered,
    note: &impl Fn(Event),
) {
    delivered.0.clear();
    match s.history(t, None).await {
        Ok(page) => {
            delivered.replace(&page, &s.user.nickname);
            note(Event::Snapshot(t.into(), page, scope));
        }
        Err(e) => note(Event::Status(detail(e))),
    }
}
async fn fetch_history(
    s: &Session,
    t: &str,
    before: Option<i64>,
    delivered: &mut Delivered,
    note: &impl Fn(Event),
) {
    delivered.0.clear();
    match s.history(t, before).await {
        Ok(page) => {
            delivered.replace(&page, &s.user.nickname);
            note(Event::History(t.into(), before, page));
        }
        Err(e) => note(Event::Status(detail(e))),
    }
}
