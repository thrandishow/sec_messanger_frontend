use super::*;
use std::sync::{Arc, Mutex};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
    sync::mpsc::unbounded_channel,
};
use tokio_tungstenite::{MaybeTlsStream, accept_async, client_async};

#[derive(Default)]
struct Fixture {
    revoked: bool,
    reject_read: bool,
    calls: Vec<String>,
    reads: Vec<Value>,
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
        let (status, value) = {
            let mut s = fixture.lock().unwrap();
            s.calls.push(path.to_owned());
            if path == "/api/messages/read" {
                s.reads.push(serde_json::from_slice(&bytes).unwrap());
            }
            let status = if path == "/api/messages/read" && s.reject_read {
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
        commands
            .send(Command::Send("#quiet".into(), "blocked".into()))
            .unwrap();
        expect!(Event::SendError(_));
        commands
            .send(Command::Upload("#quiet".into(), "wrong-path".into()))
            .unwrap();
        expect!(Event::SendError(e) if e == readable_error("FORBIDDEN"));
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
