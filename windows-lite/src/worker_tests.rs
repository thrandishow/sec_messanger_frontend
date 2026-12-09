use super::*;
use std::sync::{Arc, Mutex};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
    sync::mpsc::unbounded_channel,
};
use tokio_tungstenite::{MaybeTlsStream, accept_async, client_async};

// Exercises the real login, per-application CA and duplicate-device handshake. The
// Python dependencies are the same as the existing opt-in workspace TLS suite.
#[tokio::test]
#[ignore = "requires Python aiohttp + trustme; no system CA installation"]
async fn workspace_crud_over_verified_tls_second_device_keeps_https() {
    struct Server(std::process::Child);
    impl Drop for Server {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let _server = Server(
        std::process::Command::new(
            std::env::var_os("SHIFR_TEST_PYTHON").unwrap_or_else(|| "python".into()),
        )
        .arg("ci/fixture.py")
        .env("SHIFR_FIXTURE_DIR", root)
        .spawn()
        .unwrap(),
    );
    let port = timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(port) = std::fs::read_to_string(root.join("shifr-test-port"))
                && let Ok(port) = port.parse::<u16>()
            {
                break port;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .unwrap();
    let login = |nick: &str| Login {
        address: format!("127.0.0.1:{port}"),
        nick: nick.into(),
        password: "fixture-password".into(),
        ca: Some(root.join("shifr-test-ca.crt")),
    };
    let owner = Session::login(login("qa_member")).await.unwrap();
    let mut first = owner.socket().await.unwrap();
    let ready: Value =
        serde_json::from_str(first.next().await.unwrap().unwrap().to_text().unwrap()).unwrap();
    assert_eq!(ready["nickname"], "qa_member");
    let (commands, input) = unbounded_channel();
    let (events, mut output) = unbounded_channel();
    let scenario = async {
        commands.send(Command::Login(login("qa_member"))).unwrap();
        assert!(matches!(output.recv().await, Some(Event::Account(u, ..)) if u.role == "member"));
        while !matches!(output.recv().await, Some(Event::Disconnected(_))) {}
        let epoch = Arc::new(std::sync::atomic::AtomicU64::new(1));
        commands
            .send(Command::Workspace(
                1,
                epoch.clone(),
                crate::workspace::Work::Library,
            ))
            .unwrap();
        loop {
            if let Some(Event::Workspace(1, reply)) = output.recv().await {
                assert!(
                    matches!(reply, Ok(crate::workspace::Reply::Library(_))),
                    "valid HTTPS library was blocked by the duplicate socket"
                );
                break;
            }
        }
        commands
            .send(Command::Workspace(1, epoch, crate::workspace::Work::Roster))
            .unwrap();
        assert!(
            matches!(output.recv().await, Some(Event::Workspace(1, Err(e))) if e == readable_error("FORBIDDEN"))
        );
        // The first cookie can log out without ending the second device's session.
        owner.logout().await.unwrap();
        assert!(
            owner.socket().await.unwrap_err().is::<SessionExpired>(),
            "successful logout must retire its cookie"
        );
        assert!(owner.directory().await.unwrap_err().is::<SessionExpired>());
        commands.send(Command::Reconnect).unwrap();
        while !matches!(output.recv().await, Some(Event::Connected)) {}
        std::fs::write(root.join("release-history"), b"").unwrap();
        commands.send(Command::Select("#general".into())).unwrap();
        while !matches!(output.recv().await, Some(Event::Snapshot(t, p, _)) if t == "#general" && !p.messages.is_empty())
        {
        }
        let owner_revoked = Session::login(login("qa_member")).await.unwrap();
        let admin = Session::login(login("qa_user")).await.unwrap();
        let membership =
            crate::workspace::department(None, "Проект", "project", vec!["member-id".into()])
                .unwrap();
        admin
            .workspace(crate::workspace::Work::Save(membership))
            .await
            .unwrap();
        // A separate cookie, never locally logged out, gets a real WSS upgrade
        // 401 after server revocation, then cannot dispatch further HTTPS calls.
        assert!(
            owner_revoked
                .socket()
                .await
                .unwrap_err()
                .is::<SessionExpired>()
        );
        assert!(
            owner_revoked
                .directory()
                .await
                .unwrap_err()
                .is::<SessionExpired>()
        );
        timeout(Duration::from_secs(2), async {
            while !matches!(output.recv().await, Some(Event::LoggedOut)) {}
        })
        .await
        .expect("revoked member's closed socket did not end the HTTPS session");
        commands.send(Command::Login(login("qa_member"))).unwrap();
        while !matches!(output.recv().await, Some(Event::Account(u, ..)) if u.role == "member") {}
        while !matches!(output.recv().await, Some(Event::Connected)) {}
        commands.send(Command::Logout).unwrap();
        assert!(matches!(output.recv().await, Some(Event::LoggedOut)));
        // A second signed-in administrator may use HTTPS roster operations, including
        // one which commits and revokes their own cookie while WSS is held elsewhere.
        let mut admin_socket = admin.socket().await.unwrap();
        assert!(admin_socket.next().await.unwrap().is_ok());
        commands.send(Command::Login(login("qa_user"))).unwrap();
        while !matches!(output.recv().await, Some(Event::Disconnected(_))) {}
        let epoch = Arc::new(std::sync::atomic::AtomicU64::new(1));
        commands
            .send(Command::Workspace(
                1,
                epoch.clone(),
                crate::workspace::Work::Roster,
            ))
            .unwrap();
        let uid = loop {
            if let Some(Event::Workspace(1, Ok(crate::workspace::Reply::Roster(r)))) =
                output.recv().await
            {
                break r
                    .users
                    .into_iter()
                    .find(|u| u.nickname == "qa_user")
                    .unwrap()
                    .id;
            }
        };
        let membership =
            crate::workspace::department(None, "Второй", "second", vec![uid.clone()]).unwrap();
        commands
            .send(Command::Workspace(
                1,
                epoch.clone(),
                crate::workspace::Work::Save(membership),
            ))
            .unwrap();
        assert!(matches!(
            output.recv().await,
            Some(Event::Workspace(1, Ok(crate::workspace::Reply::Saved(..))))
        ));
        commands.send(Command::RefreshCatalog).unwrap();
        while !matches!(output.recv().await, Some(Event::LoggedOut)) {}
        commands.send(Command::Login(login("qa_user"))).unwrap();
        while !matches!(output.recv().await, Some(Event::Connected)) {}
        commands
            .send(Command::Workspace(1, epoch, crate::workspace::Work::Roster))
            .unwrap();
        assert!(
            matches!(output.recv().await, Some(Event::Workspace(1, Ok(crate::workspace::Reply::Roster(r)))) if r.members("#second") == [uid.clone()])
        );
        commands.send(Command::Logout).unwrap();
        assert!(matches!(output.recv().await, Some(Event::LoggedOut)));
        drop(commands);
    };
    timeout(Duration::from_secs(10), async {
        tokio::join!(
            run(input, |e| {
                let _ = events.send(e);
            }),
            scenario
        );
    })
    .await
    .expect("second device session fixture timed out");
}

#[derive(Default)]
struct Fixture {
    library_started: Option<tokio::sync::oneshot::Sender<()>>,
    revoked: bool,
    directory_unavailable: bool,
    reject_read: bool,
    calls: Vec<String>,
    reads: Vec<Value>,
}

#[tokio::test]
async fn identity_probe_pins_account_and_role_and_stops_cookie_after_401() {
    let http = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = http.local_addr().unwrap();
    let session = Session::loopback_fixture(addr);
    let server = async {
        for (status, id, nick, role) in [
            (200, "fixture-id", "alice", "member"),
            (200, "other-id", "alice", "member"),
            (200, "fixture-id", "other", "member"),
            (200, "fixture-id", "alice", "admin"),
            (401, "", "", ""),
        ] {
            let (mut socket, _) = http.accept().await.unwrap();
            let mut reader = BufReader::new(&mut socket);
            let mut headers = String::new();
            while reader.read_line(&mut headers).await.unwrap() > 0
                && !headers.ends_with("\r\n\r\n")
            {}
            assert!(headers.starts_with("GET /api/auth/me HTTP/1.1"));
            assert!(
                headers
                    .to_ascii_lowercase()
                    .contains("cookie: shifr_session=fixture\r\n")
            );
            let body = if status == 401 {
                "not JSON".into()
            } else {
                json!({"user":{"id":id,"nickname":nick,"role":role}}).to_string()
            };
            socket.write_all(format!("HTTP/1.1 {status} test\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        }
    };
    let client = async {
        assert!(session.verify_identity().await.is_ok());
        for _ in 0..3 {
            assert!(session.verify_identity().await.is_err());
        }
        assert!(
            session
                .verify_identity()
                .await
                .unwrap_err()
                .is::<SessionExpired>()
        );
        assert!(
            session
                .directory()
                .await
                .unwrap_err()
                .is::<SessionExpired>()
        );
    };
    timeout(Duration::from_secs(2), async {
        tokio::join!(client, server);
    })
    .await
    .expect("a request reused the expired cookie");
}

async fn serve_http(listener: TcpListener, fixture: Arc<Mutex<Fixture>>) {
    loop {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut reader = BufReader::new(&mut stream);
        let mut head = String::new();
        while reader.read_line(&mut head).await.unwrap() > 0 && !head.ends_with("\r\n\r\n") {}
        let path = head.split_ascii_whitespace().nth(1).unwrap();
        let len = head
            .to_ascii_lowercase()
            .lines()
            .find_map(|s| {
                s.strip_prefix("content-length: ")
                    .and_then(|v| v.parse().ok())
            })
            .unwrap_or(0);
        let mut bytes = vec![0; len];
        reader.read_exact(&mut bytes).await.unwrap();
        // Deliberately leave this HTTP response pending; WSS activity must still reach chat.
        if path == "/api/resources" {
            if let Some(tx) = fixture.lock().unwrap().library_started.take() {
                let _ = tx.send(());
            }
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(12)).await;
                drop(stream);
            });
            continue;
        }
        let (status, value) = {
            let mut s = fixture.lock().unwrap();
            s.calls.push(path.to_owned());
            if path == "/api/messages/read" {
                s.reads.push(serde_json::from_slice(&bytes).unwrap());
            }
            let status = if path == "/api/directory" && s.directory_unavailable {
                "503 Unavailable"
            } else if path == "/api/messages/read" && s.reject_read {
                "403 Forbidden"
            } else {
                "200 OK"
            };
            (
                status,
                match path {
                    "/api/directory" => {
                        json!({"departments":[], "channels":if s.revoked {json!([])} else {json!([{"channel":"#quiet","name":"News","kind":"channel","department":null,"canWrite":false}])}, "users":[]})
                    }
                    "/api/history?target=%23quiet" => {
                        json!({"messages":[{"id":42,"from":"bob","time":"now","text":"only this message"},{"id":43,"from":"bob","time":"now","text":"never mark this one"}]})
                    }
                    "/api/messages/activity" => {
                        json!({"messages":[{"id":42,"readCount":0,"readByMe":false,"reactions":[]}]})
                    }
                    "/api/messages/42/activity" => json!({"readers":[],"reactions":[]}),
                    "/api/messages/read" | "/api/messages/42/reaction" => Value::Null,
                    _ => panic!("unexpected network request: {path}"),
                },
            )
        };
        let body = value.to_string();
        stream.write_all(format!("HTTP/1.1 {status}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    }
}

#[tokio::test]
async fn catalog_retry_after_create_reads_only_directory_until_room_is_visible() {
    let http = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let session = Session::loopback_fixture(http.local_addr().unwrap());
    let state = Arc::new(Mutex::new(Fixture {
        directory_unavailable: true,
        revoked: true,
        ..Default::default()
    }));
    let server = tokio::spawn(serve_http(http, state.clone()));
    let mut directory = Directory::default();
    let mut old = "#previous".into();
    let mut created = Some("#quiet".to_owned());
    let mut view = View {
        account: Some(session.user.clone()),
        https_verified: true,
        ..Default::default()
    };
    let (events, mut output) = unbounded_channel();
    let note = |e| events.send(e).unwrap();
    let failed = refresh_directory(&session, &mut directory, &mut old, 0, &note).await;
    assert!(
        failed.is_ok(),
        "a directory-only failure must not terminate the signed-in lane"
    );
    assert_eq!(failed.unwrap().as_deref(), Some("#previous"));
    assert!(matches!(
        output.recv().await,
        Some(Event::DirectoryUnavailable)
    ));
    view.suspend_directory(String::new());
    assert!(view.take_confirmed_room(&mut created).is_none());
    state.lock().unwrap().directory_unavailable = false;
    refresh_directory(&session, &mut directory, &mut old, 0, &note)
        .await
        .unwrap();
    assert!(matches!(output.recv().await, Some(Event::Directory(d, _)) if !d.contains("#quiet")));
    view.replace_directory(directory.clone());
    assert!(view.take_confirmed_room(&mut created).is_none());
    state.lock().unwrap().revoked = false;
    refresh_directory(&session, &mut directory, &mut old, 0, &note)
        .await
        .unwrap();
    assert!(matches!(output.recv().await, Some(Event::Directory(d, _)) if d.contains("#quiet")));
    view.replace_directory(directory);
    view.pending = true;
    assert!(view.take_confirmed_room(&mut created).is_none());
    view.pending = false;
    assert_eq!(
        view.take_confirmed_room(&mut created).as_deref(),
        Some("#quiet")
    );
    assert!(created.is_none());
    assert_eq!(state.lock().unwrap().calls, ["/api/directory"; 3]);
    server.abort();
}

#[tokio::test]
async fn socket_changes_reconcile_access_and_never_implicitly_write_receipts() {
    let http = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let session = Session::loopback_fixture(http.local_addr().unwrap());
    let state = Arc::new(Mutex::new(Fixture::default()));
    let server = tokio::spawn(serve_http(http, state.clone()));
    let ws = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = ws.local_addr().unwrap();
    let (client, mut peer) = tokio::join!(
        async {
            client_async(
                format!("ws://{addr}/ws"),
                MaybeTlsStream::Plain(TcpStream::connect(addr).await.unwrap()),
            )
            .await
            .unwrap()
            .0
        },
        async { accept_async(ws.accept().await.unwrap().0).await.unwrap() }
    );
    let (commands, mut input) = unbounded_channel();
    let (events, mut output) = unbounded_channel();
    let runner = async move {
        let mut ws = client;
        let mut target = "#quiet".to_owned();
        let mut directory = Directory::default();
        online(
            &session,
            &mut ws,
            &mut target,
            &mut directory,
            &mut input,
            &|e| {
                events.send(e).unwrap();
            },
        )
        .await
        .unwrap();
    };
    let scenario = async {
        macro_rules! frame {
            ($data:expr) => {
                peer.send(Message::Text($data.to_string().into()))
                    .await
                    .unwrap()
            };
        }
        macro_rules! expect { ($pat:pat $(if $guard:expr)?) => { assert!(matches!(output.recv().await.unwrap(), $pat $(if $guard)?), "expected {}", stringify!($pat)); }; }
        let count = |path: &str| {
            state
                .lock()
                .unwrap()
                .calls
                .iter()
                .filter(|v| v.as_str() == path)
                .count()
        };
        frame!(json!({"type":"ready","nickname":"alice"}));
        let Event::Directory(d, 0) = output.recv().await.unwrap() else {
            panic!("missing directory")
        };
        assert!(d.contains("#quiet"));
        expect!(Event::Connected);
        let join: Value =
            serde_json::from_str(peer.next().await.unwrap().unwrap().to_text().unwrap()).unwrap();
        assert_eq!(join, json!({"type":"join","channel":"#quiet"}));
        let Event::Snapshot(_, p, prior_scope) = output.recv().await.unwrap() else {
            panic!("missing snapshot")
        };
        assert_eq!(p.messages.len(), 2);
        assert_ne!(prior_scope, 0);
        frame!(
            json!({"type":"names", "channel":"#quiet", "members":[{"nickname":"alice"},{"nickname":"bob"}]})
        );
        expect!(Event::Presence(t, p) if t == "#quiet" && p.joined && p.peers.len() == 1 && p.peers.contains("bob"));
        frame!(json!({"type":"join", "channel":"#other", "nickname":"outsider"}));
        frame!(json!({"type":"join", "channel":"#quiet", "nickname":"kate"}));
        expect!(Event::Presence(_, p) if p.peers.iter().map(String::as_str).collect::<Vec<_>>() == ["bob", "kate"]);
        frame!(json!({"type":"part", "channel":"#quiet", "nickname":"kate"}));
        expect!(Event::Presence(_, p) if p.peers.len() == 1 && p.peers.contains("bob"));
        for (room, who) in [
            ("#other", "bob"),
            ("#quiet", "kate"),
            ("#quiet", "alice"),
            ("#quiet", "bob"),
        ] {
            commands
                .send(Command::PickParticipant(room.into(), who.into()))
                .unwrap();
        }
        expect!(Event::Participant(t, n) if t == "#quiet" && n == "bob");
        frame!(json!({"type":"quit", "nickname":"bob"}));
        expect!(Event::Presence(_, p) if p.joined && p.peers.is_empty());
        commands
            .send(Command::Send("#quiet".into(), "blocked".into()))
            .unwrap();
        expect!(Event::SendError(_));
        commands
            .send(Command::Upload("#quiet".into(), "wrong-path".into()))
            .unwrap();
        expect!(Event::SendError(e) if e == readable_error("FORBIDDEN"));
        let (started, waiting) = tokio::sync::oneshot::channel();
        state.lock().unwrap().library_started = Some(started);
        commands
            .send(Command::Workspace(
                1,
                Arc::new(std::sync::atomic::AtomicU64::new(1)),
                crate::workspace::Work::Library,
            ))
            .unwrap();
        waiting.await.unwrap();
        frame!(json!({"type":"resources_changed"}));
        assert!(matches!(
            timeout(Duration::from_secs(1), output.recv())
                .await
                .expect("resource invalidation never reached the desk event lane"),
            Some(Event::ResourcesChanged)
        ));
        frame!(json!({"type":"activity_changed","ids":[42]}));
        let while_pending = timeout(Duration::from_secs(1), output.recv())
            .await
            .expect("workspace HTTP blocked live chat")
            .unwrap();
        assert!(matches!(while_pending,Event::ActivityChanged(ids) if ids==[42]));
        frame!(json!({"type":"resync"}));
        expect!(Event::Directory(_, 0));
        let Event::Snapshot(_, _, scope) = output.recv().await.unwrap() else {
            panic!("missing fresh page")
        };
        assert_ne!(scope, prior_scope);
        assert_ne!(scope, 0);
        frame!(json!({"type":"activity_changed","ids":[42,43]}));
        expect!(Event::ActivityChanged(ids) if ids==[42,43]);
        for action in [
            Action::Inspect,
            Action::Read(Box::new(|| false)),
            Action::React("👍", true),
        ] {
            commands
                .send(Command::Activity("#quiet".into(), 42, action))
                .unwrap();
            expect!(Event::Activity(t,42,Ok(_)) if t=="#quiet");
        }
        assert_eq!(
            count("/api/messages/read"),
            0,
            "history, inspection, a hidden window, reactions and socket hints are not reads"
        );
        assert_eq!(count("/api/messages/42/reaction"), 1);
        commands
            .send(Command::Activity(
                "#quiet".into(),
                42,
                Action::Read(Box::new(|| true)),
            ))
            .unwrap();
        expect!(Event::Activity(_, 42, Ok(_)));
        assert_eq!(count("/api/messages/read"), 1);
        frame!(
            json!({"type":"message","target":"#quiet","from":"alice","text":"my own","time":"now","id":44})
        );
        expect!(Event::Chat(t,m) if t=="#quiet" && m.id==44);
        // Rechecking a queued proof is mandatory and a wrong target must not even probe.
        commands
            .send(Command::VisibleRead(
                "#quiet".into(),
                prior_scope,
                0,
                Box::new(|| panic!("queued before resync")),
            ))
            .unwrap();
        expect!(Event::VisibleReadDone(0,Ok(ids)) if ids.is_empty());
        // The visibility proof was valid at enqueue, not when this single-thread worker runs it.
        let shown = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let check = shown.clone();
        commands
            .send(Command::VisibleRead(
                "#quiet".into(),
                scope,
                90,
                Box::new(move || {
                    if check.load(std::sync::atomic::Ordering::Acquire) {
                        vec![42]
                    } else {
                        vec![]
                    }
                }),
            ))
            .unwrap();
        shown.store(false, std::sync::atomic::Ordering::Release);
        expect!(Event::VisibleReadDone(90,Ok(ids)) if ids.is_empty());
        assert_eq!(count("/api/messages/read"), 1);
        for (ticket, t, ids) in [
            (1, "#quiet", vec![]),
            (2, "#wrong", vec![42]),
            (3, "#quiet", vec![0, 43]),
            (4, "#quiet", vec![42, 43]),
            (5, "#quiet", vec![42; crate::receipts::BATCH + 1]),
            (6, "#quiet", vec![44]),      // real but own
            (7, "#quiet", vec![42, 900]), // positive ID never delivered for this target
            (8, "#quiet", vec![42, 42]),  // duplicate, not distinct displayed bodies
        ] {
            commands
                .send(Command::VisibleRead(
                    t.into(),
                    scope,
                    ticket,
                    Box::new(move || {
                        assert_ne!(t, "#wrong");
                        ids
                    }),
                ))
                .unwrap();
            expect!(Event::VisibleReadDone(n,_) if n==ticket);
            assert_eq!(count("/api/messages/read"), if ticket >= 4 { 2 } else { 1 });
        }
        assert_eq!(
            state.lock().unwrap().reads,
            [json!({"ids":[42]}), json!({"ids":[42,43]})]
        );
        // Exercise the real failed POST branch, not an empty proof or a fabricated ack.
        state.lock().unwrap().reject_read = true;
        commands
            .send(Command::VisibleRead(
                "#quiet".into(),
                scope,
                92,
                Box::new(|| vec![43]),
            ))
            .unwrap();
        expect!(Event::VisibleReadDone(92, Err(_)));
        state.lock().unwrap().revoked = true;
        frame!(json!({"type":"directory_changed"}));
        expect!(Event::Directory(d,_) if !d.contains("#quiet"));
        commands
            .send(Command::VisibleRead(
                "#quiet".into(),
                scope,
                91,
                Box::new(|| panic!("revoked room was probed")),
            ))
            .unwrap();
        expect!(Event::VisibleReadDone(91,Ok(ids)) if ids.is_empty());
        // A stale UI action after revocation must not fetch or write this room.
        commands
            .send(Command::Activity(
                "#quiet".into(),
                42,
                Action::Read(Box::new(|| true)),
            ))
            .unwrap();
        commands
            .send(Command::History("#quiet".into(), None))
            .unwrap();
        let part: Value =
            serde_json::from_str(peer.next().await.unwrap().unwrap().to_text().unwrap()).unwrap();
        assert_eq!(part, json!({"type":"part","channel":"#quiet"}));
        // A closed workspace cannot read or write using a command queued before ACL refresh.
        let stamp = Arc::new(std::sync::atomic::AtomicU64::new(2));
        commands
            .send(Command::Workspace(1, stamp, crate::workspace::Work::Roster))
            .unwrap();
        expect!(Event::Workspace(1, Err(_)));
        assert_eq!(count("/api/admin/users"), 0);
        // Some servers recheck the *new* ACL even for PART. The rejected subscription
        // must not occupy a broker slot for the rest of the session.
        frame!(json!({"type":"error","code":"FORBIDDEN"}));
        assert!(matches!(
            peer.next().await.unwrap().unwrap(),
            Message::Close(_)
        ));
        drop(commands);
    };
    timeout(Duration::from_secs(8), async {
        tokio::join!(runner, scenario);
    })
    .await
    .expect("worker fixture timed out");
    let calls = &state.lock().unwrap().calls;
    assert_eq!(
        calls
            .iter()
            .filter(|p| p.as_str() == "/api/messages/read")
            .count(),
        3
    );
    assert_eq!(
        calls
            .iter()
            .filter(|p| p.starts_with("/api/history?"))
            .count(),
        2
    );
    server.abort();
}
