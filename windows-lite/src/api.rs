use crate::{
    activity::{Activity, ActivityDetail},
    model::*,
};
use anyhow::{Context, Result, anyhow, bail, ensure};
use native_tls::TlsConnector;
use reqwest::{Client, RequestBuilder, Response, Url, header};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::json;
use std::{
    fs::File,
    io::{Read, Write},
    net::Ipv4Addr,
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::{net::TcpStream, time::timeout};
use tokio_tungstenite::{
    Connector, MaybeTlsStream, WebSocketStream, connect_async_tls_with_config,
    tungstenite::{client::IntoClientRequest, protocol::WebSocketConfig},
};

const FILE_LIMIT: usize = 10 * 1024 * 1024;
pub type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

pub struct Login {
    pub address: String,
    pub nick: String,
    pub password: String,
    pub ca: Option<PathBuf>,
}

pub fn endpoint(raw: &str) -> Result<Url> {
    let raw = raw.trim();
    let explicit = raw.contains("://");
    let mut u = Url::parse(&if explicit {
        raw.into()
    } else {
        format!("https://{raw}")
    })
    .context("Введите адрес вида 192.168.1.10:8443.")?;
    ensure!(
        u.scheme() == "https"
            && u.username().is_empty()
            && u.password().is_none()
            && u.path() == "/"
            && u.query().is_none()
            && u.fragment().is_none(),
        "Нужен HTTPS-адрес без пути и параметров."
    );
    let host = u.host_str().unwrap_or_default();
    ensure!(
        host == "localhost"
            || host
                .parse::<Ipv4Addr>()
                .is_ok_and(|ip| ip.is_private() || ip.is_loopback() || ip.is_link_local()),
        "Введите IPv4-адрес сервера в локальной сети."
    );
    if !explicit && !raw.contains(':') {
        u.set_port(Some(8443))
            .map_err(|_| anyhow!("Проверьте порт."))?;
    }
    ensure!(u.port_or_known_default() != Some(0), "Проверьте порт.");
    Ok(u)
}

fn file_bytes(path: &Path, limit: usize) -> Result<Vec<u8>> {
    let file = File::open(path).context("Не удалось открыть файл.")?;
    ensure!(
        file.metadata()?.len() <= limit as u64,
        "Файл превышает допустимый размер."
    );
    let mut data = Vec::new();
    file.take(limit as u64 + 1).read_to_end(&mut data)?;
    ensure!(
        !data.is_empty() && data.len() <= limit,
        "Недопустимый размер файла."
    );
    Ok(data)
}

pub struct Session {
    pub user: User,
    base: Url,
    client: Client,
    tls: TlsConnector,
    cookie: header::HeaderValue,
    expired: std::sync::atomic::AtomicBool,
}

#[derive(Debug)]
pub(crate) struct SessionExpired;
impl std::fmt::Display for SessionExpired {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&readable_error("UNAUTHORIZED"))
    }
}
impl std::error::Error for SessionExpired {}

#[derive(Deserialize)]
struct Account {
    user: User,
}

async fn checked(response: Response) -> Result<Response> {
    if response.status().is_success() {
        return Ok(response);
    }
    let status = response.status().as_u16();
    if status == 401 {
        return Err(SessionExpired.into()); // Do not wait for, or depend on, a JSON error body.
    }
    let error = response
        .json::<serde_json::Value>()
        .await
        .unwrap_or_default();
    bail!(
        "{}",
        readable_error(error["error"].as_str().unwrap_or(&status.to_string()))
    );
}
impl Session {
    #[cfg(test)]
    pub(crate) fn loopback_fixture(addr: std::net::SocketAddr) -> Self {
        assert!(addr.ip().is_loopback());
        Self {
            user: User {
                id: "fixture-id".into(),
                nickname: "alice".into(),
                role: "member".into(),
            },
            base: Url::parse(&format!("http://{addr}/")).unwrap(),
            client: Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(3))
                .build()
                .unwrap(),
            tls: TlsConnector::new().unwrap(),
            cookie: header::HeaderValue::from_static("shifr_session=fixture"),
            expired: false.into(),
        }
    }
    pub async fn login(login: Login) -> Result<Self> {
        let base = endpoint(&login.address)?;
        let mut tls = TlsConnector::builder();
        let mut http = Client::builder()
            .use_native_tls()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(25))
            .connect_timeout(Duration::from_secs(7));
        if let Some(p) = login.ca {
            let pem = file_bytes(&p, 64 * 1024).context("Проверьте публичный ca.crt.")?;
            tls.add_root_certificate(
                native_tls::Certificate::from_pem(&pem)
                    .context("Нужен публичный сертификат PEM.")?,
            );
            http = http.add_root_certificate(reqwest::Certificate::from_pem(&pem)?);
        }
        let tls = tls.build()?;
        let client = http.build()?;
        let response = checked(
            client
                .post(base.join("api/auth/login")?)
                .header(header::ORIGIN, base.origin().ascii_serialization())
                .json(&json!({"nickname": login.nick.trim(),"password": login.password}))
                .send()
                .await
                .context("Не удалось подключиться. Проверьте сеть, IP и доверие к ca.crt.")?,
        )
        .await
        .map_err(|e| {
            if e.is::<SessionExpired>() {
                anyhow!(readable_error("INVALID_CREDENTIALS"))
            } else {
                e
            }
        })?;
        let cookie = response
            .headers()
            .get_all(header::SET_COOKIE)
            .iter()
            .filter_map(|v| v.to_str().ok())
            .filter_map(|s| s.split(';').next())
            .find(|s| s.starts_with("shifr_session=") && s.len() > "shifr_session=".len())
            .ok_or_else(|| anyhow!("Сервер не выдал сессию."))?;
        let mut cookie = header::HeaderValue::from_str(cookie)?;
        cookie.set_sensitive(true);
        let user = response.json::<Account>().await?.user;
        ensure!(
            !user.id.is_empty() && user.nickname.eq_ignore_ascii_case(login.nick.trim()),
            "Сервер вернул другой аккаунт."
        );
        Ok(Self {
            user,
            base,
            client,
            tls,
            cookie,
            expired: false.into(),
        })
    }
    pub async fn verify_identity(&self) -> Result<()> {
        let current: Account = self.get_json("api/auth/me", &[]).await?;
        ensure!(
            current.user == self.user,
            "Сервер не подтвердил текущий аккаунт и его права. Войдите снова."
        );
        Ok(())
    }
    pub fn web_url(&self) -> &Url {
        &self.base
    }
    fn request(&self, method: reqwest::Method, path: &str) -> Result<RequestBuilder> {
        if self.expired.load(std::sync::atomic::Ordering::Acquire) {
            return Err(SessionExpired.into());
        }
        let url = self.base.join(path)?;
        ensure!(
            path.starts_with("api/")
                && url.origin() == self.base.origin()
                && url.path().starts_with("/api/")
                && url.fragment().is_none(),
            "Неверный адрес запроса."
        );
        Ok(self
            .client
            .request(method, url)
            .header(header::ORIGIN, self.base.origin().ascii_serialization())
            .header(header::COOKIE, self.cookie.clone()))
    }
    async fn get_json<T: DeserializeOwned>(
        &self,
        path: &str,
        query: &[(&str, String)],
    ) -> Result<T> {
        Ok(self
            .check(
                self.request(reqwest::Method::GET, path)?
                    .query(query)
                    .send()
                    .await?,
            )
            .await?
            .json()
            .await?)
    }
    pub async fn directory(&self) -> Result<Directory> {
        self.get_json("api/directory", &[]).await
    }
    async fn check(&self, response: Response) -> Result<Response> {
        if response.status().as_u16() == 401 {
            // A multi-step workspace action must not reuse this cookie, even for cleanup.
            self.expired
                .store(true, std::sync::atomic::Ordering::Release);
        }
        checked(response).await
    }
    async fn post_json(&self, path: &str, body: serde_json::Value) -> Result<Response> {
        self.check(
            self.request(reqwest::Method::POST, path)?
                .json(&body)
                .send()
                .await?,
        )
        .await
    }
    pub async fn activity(&self, id: i64) -> Result<Activity> {
        #[derive(Deserialize)]
        struct Batch {
            messages: Vec<Activity>,
        }
        let batch: Batch = self
            .post_json("api/messages/activity", json!({"ids":[id]}))
            .await?
            .json()
            .await?;
        batch
            .messages
            .into_iter()
            .find(|m| m.id == id)
            .context("Сведения по выбранному сообщению не найдены.")
    }
    pub async fn activity_detail(&self, id: i64) -> Result<ActivityDetail> {
        self.get_json(&format!("api/messages/{id}/activity"), &[])
            .await
    }
    // Only the visibility-checked dispatcher constructs automatic batches, never history().
    pub async fn mark_visible(&self, ids: &[i64]) -> Result<()> {
        ensure!(
            crate::receipts::valid_batch(ids),
            "Неверная выборка видимых сообщений."
        );
        self.post_json("api/messages/read", json!({"ids":ids}))
            .await?;
        Ok(())
    }
    pub async fn mark_read(&self, id: i64) -> Result<()> {
        self.post_json("api/messages/read", json!({"ids":[id]}))
            .await?;
        Ok(())
    }
    pub async fn set_reaction(&self, id: i64, emoji: &str, active: bool) -> Result<()> {
        self.post_json(
            &format!("api/messages/{id}/reaction"),
            json!({"emoji":emoji,"active":active}),
        )
        .await?;
        Ok(())
    }
    pub async fn history(&self, target: &str, before: Option<i64>) -> Result<Page> {
        let mut q = vec![("target", target.into())];
        if let Some(id) = before {
            q.push(("before", id.to_string()));
        }
        self.get_json("api/history", &q).await
    }
    #[cfg(test)]
    pub async fn workspace(&self, work: crate::workspace::Work) -> Result<crate::workspace::Reply> {
        self.workspace_guarded(work, || true).await
    }
    pub async fn workspace_guarded(
        &self,
        work: crate::workspace::Work,
        current: impl Fn() -> bool,
    ) -> Result<crate::workspace::Reply> {
        ensure!(current(), "Рабочее пространство закрыто или обновлено.");
        use crate::workspace::*;
        let role = &self.user.role;
        match work {
            Work::Roster => {
                ensure!(role == "admin", "{}", readable_error("FORBIDDEN"));
                Ok(Reply::Roster(self.get_json("api/admin/users", &[]).await?))
            }
            Work::Audit(before) => {
                ensure!(role == "admin", "{}", readable_error("FORBIDDEN"));
                let q = before.map(|i| ("before", i.to_string()));
                Ok(Reply::Audit(
                    self.get_json("api/admin/audit", q.as_slice()).await?,
                ))
            }
            Work::Library => Ok(Reply::Library(self.get_json("api/resources", &[]).await?)),
            Work::OpenLink(selected) => {
                let fresh = self.get_json("api/resources", &[]).await?;
                ensure!(
                    current(),
                    "Открытие ссылки отменено: рабочее пространство закрыто или обновлено."
                );
                let url = selected.authorized_url(&fresh)?;
                Ok(Reply::AuthorizedLink(fresh, url))
            }
            Work::Download(id, path) => {
                self.download_guarded(&id, &path, current).await?;
                Ok(Reply::Downloaded)
            }
            Work::Save(mut m) => {
                ensure!(m.group.writable(role), "{}", readable_error("FORBIDDEN"));
                let path = m.path()?;
                if m.delete {
                    let reply = self
                        .request(reqwest::Method::POST, &path)?
                        .json(&m.body)
                        .send()
                        .await?;
                    let status = reply.status();
                    if matches!(status.as_u16(), 404 | 405 | 501)
                        || status.is_success() && status.as_u16() != 204
                    {
                        bail!(
                            "Удаление с проверкой версии не подтверждено: запись недоступна или сервер не поддерживает эту операцию. Запрос не повторялся."
                        );
                    }
                    self.check(reply).await?;
                    return Ok(Reply::Saved(m.group, None));
                }
                let mut staged = None;
                if let Some(p) = m.upload {
                    let f = self.upload_scoped("resource-draft", None, &p).await?;
                    let cleanup = crate::workspace::draft_cleanup(&f.id)?;
                    m.body["fileId"] = json!(f.id);
                    staged = Some(cleanup);
                }
                let room = if m.group == Group::Room {
                    m.body["channel"].as_str().map(str::to_owned)
                } else {
                    None
                };
                let posted = if current() {
                    self.post_json(&path, m.body).await
                } else {
                    Err(anyhow!(
                        "Публикация отменена: рабочее пространство закрыто или обновлено."
                    ))
                };
                if let Err(e) = posted {
                    if let Some(cleanup) = staged {
                        let _ = self.post_json(&cleanup, json!({})).await;
                    }
                    return Err(e);
                }
                Ok(Reply::Saved(m.group, room))
            }
        }
    }
    pub async fn upload(&self, target: &str, path: &Path) -> Result<Attachment> {
        self.upload_scoped("chat", Some(target), path).await
    }
    async fn upload_scoped(
        &self,
        scope: &str,
        target: Option<&str>,
        path: &Path,
    ) -> Result<Attachment> {
        let name = path
            .file_name()
            .and_then(|v| v.to_str())
            .ok_or_else(|| anyhow!("Не удалось прочитать имя документа."))?;
        let bytes = file_bytes(path, FILE_LIMIT)?;
        let response = self
            .check(
                self.request(reqwest::Method::POST, "api/files")?
                    .query(&[("scope", scope), ("name", name)])
                    .query(target.map(|t| ("target", t)).as_slice())
                    .header(header::CONTENT_TYPE, "application/octet-stream")
                    .body(bytes)
                    .send()
                    .await?,
            )
            .await?;
        #[derive(Deserialize)]
        struct Upload {
            file: Attachment,
        }
        Ok(response.json::<Upload>().await?.file)
    }
    pub async fn download(&self, id: &str, path: &Path) -> Result<()> {
        self.download_guarded(id, path, || true).await
    }
    async fn download_guarded(
        &self,
        id: &str,
        path: &Path,
        current: impl Fn() -> bool,
    ) -> Result<()> {
        let encoded = crate::workspace::segment(id)?;
        let mut r = self
            .check(
                self.request(reqwest::Method::GET, &format!("api/files/{encoded}"))?
                    .send()
                    .await?,
            )
            .await?;
        let mut temp =
            tempfile::NamedTempFile::new_in(path.parent().context("Не выбрана папка.")?)?;
        let mut total = 0;
        while let Some(chunk) = r.chunk().await? {
            total += chunk.len();
            ensure!(total <= FILE_LIMIT, "Слишком большой файл.");
            temp.write_all(&chunk)?;
        }
        ensure!(total > 0, "Пустой ответ сервера.");
        temp.flush()?;
        ensure!(
            current(),
            "Скачивание отменено: рабочее пространство закрыто или обновлено."
        );
        temp.persist(path)?;
        Ok(())
    }
    pub async fn logout(&self) -> Result<()> {
        self.check(
            self.request(reqwest::Method::POST, "api/auth/logout")?
                .json(&json!({}))
                .send()
                .await?,
        )
        .await?;
        self.expired
            .store(true, std::sync::atomic::Ordering::Release);
        Ok(())
    }
    pub async fn socket(&self) -> Result<Socket> {
        if self.expired.load(std::sync::atomic::Ordering::Acquire) {
            return Err(SessionExpired.into());
        }
        let mut url = self.base.join("ws")?;
        url.set_scheme("wss")
            .map_err(|_| anyhow!("Не удалось сформировать WSS-адрес."))?;
        let mut req = url.as_str().into_client_request()?;
        req.headers_mut().insert(
            header::ORIGIN,
            self.base.origin().ascii_serialization().parse()?,
        );
        req.headers_mut()
            .insert(header::COOKIE, self.cookie.clone());
        let config = WebSocketConfig::default()
            .max_message_size(Some(256 * 1024))
            .max_frame_size(Some(256 * 1024));
        let result = timeout(
            Duration::from_secs(10),
            connect_async_tls_with_config(
                req,
                Some(config),
                true,
                Some(Connector::NativeTls(self.tls.clone())),
            ),
        )
        .await?;
        match result {
            Ok((socket, _)) => Ok(socket),
            Err(tokio_tungstenite::tungstenite::Error::Http(r)) if r.status().as_u16() == 409 => {
                bail!("{}", readable_error("ALREADY_CONNECTED"))
            }
            Err(tokio_tungstenite::tungstenite::Error::Http(r)) if r.status().as_u16() == 401 => {
                self.expired
                    .store(true, std::sync::atomic::Ordering::Release);
                Err(SessionExpired.into())
            }
            Err(e) => Err(e).context("Не удалось открыть защищённый канал сообщений"),
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn activity_uses_authenticated_endpoints_and_explicit_single_message_writes() {
        use std::{
            io::{BufRead, BufReader},
            net::TcpListener,
        };
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let s = Session::loopback_fixture(listener.local_addr().unwrap());
        let origin = s.web_url().origin().ascii_serialization();
        let server = std::thread::spawn(move || {
            let summary = json!({"messages":[{"id":42,"readCount":2,"readByMe":false,"reactions":[{"emoji":"👍","count":1,"mine":true}]}]});
            let details = json!({"readers":[{"nickname":"bob","readAt":"2026-01-02T03:04:05.000Z"}],"reactions":[{"emoji":"👍","users":[{"nickname":"alice"}]}]});
            for (method, path, body, reply) in [
                (
                    "POST",
                    "/api/messages/activity",
                    Some(json!({"ids":[42]})),
                    Some(summary),
                ),
                ("GET", "/api/messages/42/activity", None, Some(details)),
                (
                    "POST",
                    "/api/messages/read",
                    Some(json!({"ids":[42]})),
                    None,
                ),
                (
                    "POST",
                    "/api/messages/42/reaction",
                    Some(json!({"emoji":"👍","active":false})),
                    None,
                ),
            ] {
                let (mut socket, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(&socket);
                let mut head = String::new();
                while reader.read_line(&mut head).unwrap() > 0 && !head.ends_with("\r\n\r\n") {}
                assert!(
                    head.starts_with(&format!("{method} {path} HTTP/1.1\r\n")),
                    "{head}"
                );
                let headers = head.to_ascii_lowercase();
                assert!(headers.contains("\r\ncookie: shifr_session=fixture\r\n"));
                assert!(headers.contains(&format!("\r\norigin: {origin}\r\n")));
                let len = headers
                    .lines()
                    .find_map(|line| line.strip_prefix("content-length: "))
                    .unwrap_or("0")
                    .parse()
                    .unwrap();
                let mut bytes = vec![0; len];
                reader.read_exact(&mut bytes).unwrap();
                assert_eq!(
                    serde_json::from_slice::<serde_json::Value>(&bytes).ok(),
                    body
                );
                let status = if reply.is_some() {
                    "200 OK"
                } else {
                    "204 No Content"
                };
                let payload = reply.map(|r| r.to_string()).unwrap_or_default();
                write!(socket, "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{payload}", payload.len()).unwrap();
            }
        });
        let a = s.activity(42).await.unwrap();
        assert_eq!((a.id, a.read_count, a.read_by_me), (42, 2, false));
        assert_eq!(
            (
                &*a.reactions[0].emoji,
                a.reactions[0].count,
                a.reactions[0].mine
            ),
            ("👍", 1, true)
        );
        let details = s.activity_detail(42).await.unwrap();
        assert_eq!(
            (&*details.readers[0].nickname, &*details.readers[0].read_at),
            ("bob", "2026-01-02T03:04:05.000Z")
        );
        assert_eq!(
            (
                &*details.reactions[0].emoji,
                &*details.reactions[0].users[0].nickname
            ),
            ("👍", "alice")
        );
        assert!(s.mark_visible(&[42, 42]).await.is_err());
        assert!(
            s.mark_visible(&[crate::receipts::MAX_ID + 1])
                .await
                .is_err()
        );
        s.mark_read(42).await.unwrap();
        s.set_reaction(42, "👍", false).await.unwrap();
        server.join().unwrap();
    }
    #[tokio::test]
    async fn private_draft_is_cleaned_only_after_rejected_publish() {
        use crate::workspace::*;
        use std::{
            io::{BufRead, BufReader},
            net::TcpListener,
        };
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut s = Session::loopback_fixture(server.local_addr().unwrap());
        s.user.role = "moderator".into();
        let handle = std::thread::spawn(move || {
            for (path, status, reply) in [
                (
                    "/api/files?scope=resource-draft&name=doc.txt",
                    200,
                    r#"{"file":{"id":"draft-id","name":"doc.txt"}}"#,
                ),
                ("/api/resources/items", 409, r#"{"error":"STALE_RESOURCE"}"#),
                ("/api/resources/drafts/draft-id/delete", 200, "{}"),
            ] {
                let (mut sock, _) = server.accept().unwrap();
                let mut reader = BufReader::new(&sock);
                let mut head = String::new();
                while reader.read_line(&mut head).unwrap() > 0 && !head.ends_with("\r\n\r\n") {}
                assert!(head.starts_with(&format!("POST {path} HTTP/1.1")), "{head}");
                let headers = head.to_ascii_lowercase();
                assert!(headers.contains("cookie: shifr_session=fixture"));
                assert!(headers.contains("origin: http://127.0.0.1:"));
                let n = headers
                    .lines()
                    .find_map(|l| l.strip_prefix("content-length: "))
                    .unwrap()
                    .parse()
                    .unwrap();
                let mut bytes = vec![0; n];
                reader.read_exact(&mut bytes).unwrap();
                if path.contains('?') {
                    assert_eq!(bytes, b"private bytes")
                } else if path.ends_with("items") {
                    let body: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                    assert_eq!(body["fileId"], "draft-id");
                    assert_eq!(body["expectedFolderRevision"], 4);
                    assert!(body.get("url").is_none());
                } else {
                    assert_eq!(bytes, b"{}");
                }
                write!(sock,"HTTP/1.1 {status} Reply\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{reply}",reply.len()).unwrap();
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("doc.txt");
        std::fs::write(&p, b"private bytes").unwrap();
        let f: Folder = serde_json::from_value(
            json!({"id":"f","revision":4,"name":"F","position":0,"department":null}),
        )
        .unwrap();
        let m = item(
            None,
            &f,
            &ItemFields {
                title: "Doc",
                description: "",
                category: "",
                tags: "",
                position: "0",
            },
            Source::Upload(p),
        )
        .unwrap();
        assert!(s.workspace(Work::Save(m)).await.is_err());
        handle.join().unwrap();
    }
    #[tokio::test]
    async fn revoked_workspace_never_publishes_staged_file() {
        use crate::workspace::*;
        use std::{
            io::{BufRead, BufReader},
            net::TcpListener,
            sync::{
                Arc,
                atomic::{AtomicBool, Ordering},
            },
        };
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut session = Session::loopback_fixture(server.local_addr().unwrap());
        session.user.role = "moderator".into();
        let valid = Arc::new(AtomicBool::new(true));
        let revoked = valid.clone();
        let thread = std::thread::spawn(move || {
            for (path, response) in [
                (
                    "/api/files?scope=resource-draft&name=doc.txt",
                    r#"{"file":{"id":"draft-id","name":"doc.txt"}}"#,
                ),
                ("/api/resources/drafts/draft-id/delete", "{}"),
            ] {
                let (mut sock, _) = server.accept().unwrap();
                let mut reader = BufReader::new(&sock);
                let mut head = String::new();
                while reader.read_line(&mut head).unwrap() > 0 && !head.ends_with("\r\n\r\n") {}
                assert!(head.starts_with(&format!("POST {path} HTTP/1.1")));
                revoked.store(false, Ordering::Release);
                write!(
                    sock,
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{response}",
                    response.len()
                )
                .unwrap();
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("doc.txt");
        std::fs::write(&p, b"fixture").unwrap();
        let f: Folder = serde_json::from_value(
            json!({"id":"f","revision":4,"name":"F","position":0,"department":null}),
        )
        .unwrap();
        let m = item(
            None,
            &f,
            &ItemFields {
                title: "Doc",
                description: "",
                category: "",
                tags: "",
                position: "0",
            },
            Source::Upload(p),
        )
        .unwrap();
        assert!(
            session
                .workspace_guarded(Work::Save(m), || valid.load(Ordering::Acquire))
                .await
                .is_err()
        );
        thread.join().unwrap();
    }
    #[test]
    fn authenticated_requests_never_leave_the_api_origin() {
        let session = Session::loopback_fixture("127.0.0.1:1234".parse().unwrap());
        for path in [
            "https://outside.invalid/api/files",
            "//outside.invalid/api/files",
            "api/../ws",
        ] {
            assert!(
                session.request(reqwest::Method::GET, path).is_err(),
                "{path}"
            );
        }
        assert!(
            session
                .request(reqwest::Method::GET, "api/resources")
                .is_ok()
        );
    }
    #[test]
    fn accepts_only_local_https() {
        assert_eq!(
            endpoint("192.168.1.10").unwrap().as_str(),
            "https://192.168.1.10:8443/"
        );
        assert_eq!(
            endpoint("127.0.0.1:443").unwrap().port_or_known_default(),
            Some(443)
        );
        for url in [
            "http://192.168.1.1",
            "https://example.org",
            "8.8.8.8",
            "https://user@10.1.1.1",
            "10.0.0.1/x",
        ] {
            assert!(endpoint(url).is_err());
        }
    }
}
