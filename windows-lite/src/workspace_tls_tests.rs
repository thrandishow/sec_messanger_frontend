//! Opt-in end-to-end wire suite: uses the same native Session/forms as Win32 against
//! the CI fixture on a random loopback port with a fresh, application-only CA.
use crate::{
    api::{Login, Session},
    workspace::*,
};
use std::{
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};
// Assert the literal request target (before URL decoding), its session and its body.
async fn wire_fixture(
    replies: Vec<(&'static str, u16, &'static str)>,
) -> (Session, tokio::task::JoinHandle<Vec<Vec<u8>>>) {
    use tokio::{
        io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
        net::TcpListener,
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let session = Session::loopback_fixture(listener.local_addr().unwrap());
    let origin = session.web_url().origin().ascii_serialization();
    let server = tokio::spawn(async move {
        let mut bodies = vec![];
        for (request, status, reply) in replies {
            let (mut stream, _) = tokio::time::timeout(Duration::from_secs(5), listener.accept())
                .await
                .unwrap()
                .unwrap();
            let mut reader = BufReader::new(&mut stream);
            let mut headers = String::new();
            while reader.read_line(&mut headers).await.unwrap() > 0
                && !headers.ends_with("\r\n\r\n")
            {}
            assert_eq!(
                headers.lines().next(),
                Some(format!("{request} HTTP/1.1").as_str())
            );
            let headers = headers.to_ascii_lowercase();
            assert!(headers.contains("\r\ncookie: shifr_session=fixture\r\n"));
            assert!(headers.contains(&format!("\r\norigin: {origin}\r\n")));
            let len = headers
                .lines()
                .find_map(|s| s.strip_prefix("content-length: "))
                .unwrap_or("0")
                .parse()
                .unwrap();
            let mut body = vec![0; len];
            reader.read_exact(&mut body).await.unwrap();
            bodies.push(body);
            stream.write_all(format!("HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{reply}", reply.len()).as_bytes()).await.unwrap();
        }
        bodies
    });
    (session, server)
}

#[tokio::test]
async fn file_ids_are_one_exact_segment_and_server_access_decides() {
    let route = "GET /api/files/old_01.v2%2F%C3%A9%20%23%25";
    let (s, server) = wire_fixture(vec![
        (route, 200, "synthetic bytes"),
        (route, 404, r#"{"error":"NOT_FOUND"}"#),
    ])
    .await;
    let id = "old_01.v2/é #%";
    let tmp = tempfile::tempdir().unwrap();
    let dest = tmp.path().join("received");
    s.workspace(Work::Download(id.into(), dest.clone()))
        .await
        .unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), b"synthetic bytes");
    std::fs::write(&dest, b"existing local content").unwrap();
    assert!(s.download(id, &dest).await.is_err());
    assert_eq!(std::fs::read(&dest).unwrap(), b"existing local content");
    assert_eq!(server.await.unwrap(), [vec![], vec![]] as [Vec<u8>; 2]);
}

#[tokio::test]
async fn file_and_conditional_operations_stop_using_a_revoked_cookie() {
    let tmp = tempfile::tempdir().unwrap();
    let local = tmp.path().join("file.bin");
    std::fs::write(&local, b"unchanged bytes").unwrap();
    for (index, route) in [
        "GET /api/files/file",
        "POST /api/files?scope=chat&name=file.bin&target=colleague",
        "POST /api/resources/items/i/delete-if-current",
        "POST /api/auth/logout",
    ]
    .into_iter()
    .enumerate()
    {
        let (mut s, server) = wire_fixture(vec![(route, 401, "")]).await;
        s.user.role = "admin".into();
        let result = match index {
            0 => s.download("file", &local).await,
            1 => s.upload("colleague", &local).await.map(|_| ()),
            2 => s
                .workspace(Work::Save(remove(Group::Item, "i", Some(2)).unwrap()))
                .await
                .map(|_| ()),
            _ => s.logout().await,
        };
        assert!(result.unwrap_err().is::<crate::api::SessionExpired>());
        assert_eq!(server.await.unwrap().len(), 1);
        assert!(
            s.directory()
                .await
                .unwrap_err()
                .is::<crate::api::SessionExpired>(),
            "{route} left an expired cookie usable"
        );
        assert_eq!(std::fs::read(&local).unwrap(), b"unchanged bytes");
    }
}

#[tokio::test]
async fn confirmed_logout_retires_cookie_before_another_request() {
    let (s, server) = wire_fixture(vec![("POST /api/auth/logout", 200, "{}")]).await;
    s.logout().await.unwrap();
    assert_eq!(server.await.unwrap().len(), 1);
    assert!(
        s.directory()
            .await
            .unwrap_err()
            .is::<crate::api::SessionExpired>()
    );
    assert!(
        s.socket()
            .await
            .unwrap_err()
            .is::<crate::api::SessionExpired>()
    );
}

#[tokio::test]
async fn legacy_account_rejection_never_replays_stale_fields() {
    let (mut s, server) = wire_fixture(vec![
        (
            "POST /api/admin/users/old_01.v2%2F%C3%A9%20",
            400,
            r#"{"error":"INVALID_INPUT"}"#,
        ),
        ("GET /api/directory", 200, r#"{"channels":[],"users":[]}"#),
    ])
    .await;
    s.user.role = "admin".into();
    let old = Account {
        id: "old_01.v2/é ".into(),
        nickname: "reader".into(),
        role: "member".into(),
        active: 1,
        departments: vec!["#ops".into()],
    };
    let change = account(Some(&old), "reader", "", "member", true, vec![]).unwrap();
    assert_eq!(
        s.workspace(Work::Save(change))
            .await
            .unwrap_err()
            .to_string(),
        crate::model::readable_error("INVALID_INPUT")
    );
    s.directory().await.unwrap(); // Next wire request: never a broad update after rejection.
    let bodies = server.await.unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&bodies[0]).unwrap(),
        serde_json::json!({"departments":[],"expectedDepartments":["#ops"]})
    );
}

#[tokio::test]
async fn legacy_department_rejection_never_replays_a_full_edit() {
    let (mut s, server) = wire_fixture(vec![
        (
            "POST /api/admin/departments/%23ops",
            400,
            r#"{"error":"INVALID_INPUT"}"#,
        ),
        ("GET /api/directory", 200, r#"{"channels":[],"users":[]}"#),
    ])
    .await;
    s.user.role = "admin".into();
    let old = DepartmentSnapshot {
        department: crate::model::Department {
            name: "Shift".into(),
            channel: "#ops".into(),
        },
        members: vec![" user/一 ".into()],
    };
    let change = department(Some(&old), "Shift", "", vec![]).unwrap();
    let error = s.workspace(Work::Save(change)).await.unwrap_err();
    assert_eq!(
        error.to_string(),
        crate::model::readable_error("INVALID_INPUT")
    );
    s.directory().await.unwrap();
    let bodies = server.await.unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&bodies[0]).unwrap(),
        serde_json::json!({"members":[],"expectedMembers":[" user/一 "]})
    );
}

#[tokio::test]
async fn resource_delete_uses_only_the_checked_route_and_does_not_retry() {
    let (mut s, server) = wire_fixture(vec![
        (
            "POST /api/resources/items/item_1.v2/delete-if-current",
            409,
            r#"{"error":"STALE_RESOURCE"}"#,
        ),
        (
            "POST /api/resources/folders/shelf/delete-if-current",
            404,
            "",
        ),
        (
            "POST /api/resources/folders/shelf/delete-if-current",
            405,
            "",
        ),
        (
            "POST /api/resources/folders/shelf/delete-if-current",
            501,
            "",
        ),
        (
            "POST /api/resources/folders/shelf/delete-if-current",
            200,
            "legacy html response",
        ),
        (
            "POST /api/resources/items/item_1.v2/delete-if-current",
            204,
            "",
        ),
    ])
    .await;
    s.user.role = "moderator".into();
    for invalid in [None, Some(0), Some(-1)] {
        assert!(remove(Group::Item, "item_1.v2", invalid).is_err());
    }
    let save = |group, id| Work::Save(remove(group, id, Some(7)).unwrap());
    let expired = s
        .workspace(save(Group::Item, "item_1.v2"))
        .await
        .unwrap_err();
    assert_eq!(
        expired.to_string(),
        crate::model::readable_error("STALE_RESOURCE")
    );
    for _ in 0..4 {
        let unsupported = s.workspace(save(Group::Folder, "shelf")).await.unwrap_err();
        assert!(unsupported.to_string().contains("проверкой версии"));
    }
    assert!(matches!(
        s.workspace(save(Group::Item, "item_1.v2")).await.unwrap(),
        Reply::Saved(..)
    ));
    for body in server.await.unwrap() {
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            serde_json::json!({"expectedRevision":7})
        );
    }
}

#[tokio::test]
async fn upload_uses_the_exact_room_or_peer_and_resource_drafts_have_no_chat_target() {
    let file = r#"{"file":{"id":"f_1.v2","name":"sample.bin"}}"#;
    let (mut s, server) = wire_fixture(vec![
        (
            "POST /api/files?scope=chat&name=sample.bin&target=%23project",
            201,
            file,
        ),
        (
            "POST /api/files?scope=chat&name=sample.bin&target=colleague",
            201,
            file,
        ),
        (
            "POST /api/files?scope=resource-draft&name=sample.bin",
            201,
            file,
        ),
        ("POST /api/resources/items", 201, "{}"),
    ])
    .await;
    s.user.role = "moderator".into();
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("sample.bin");
    std::fs::write(&path, b"sample").unwrap();
    for target in ["#project", "colleague"] {
        assert_eq!(s.upload(target, &path).await.unwrap().id, "f_1.v2");
    }
    let dest: Folder = serde_json::from_value(serde_json::json!({"id":"dept_shelf","revision":4,"position":0,"name":"Shelf","department":"#ops"})).unwrap();
    let fields = ItemFields {
        title: "Doc",
        description: "",
        category: "File",
        tags: "",
        position: "0",
    };
    s.workspace(Work::Save(
        item(None, &dest, &fields, Source::Upload(path)).unwrap(),
    ))
    .await
    .unwrap();
    let bodies = server.await.unwrap();
    assert!(bodies[..3].iter().all(|body| body == b"sample"));
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&bodies[3]).unwrap(),
        serde_json::json!({
            "folderId":"dept_shelf","expectedFolderRevision":4,"position":0,"title":"Doc","description":"","type":"File","tags":[],"fileId":"f_1.v2"
        })
    );
}

#[tokio::test]
async fn selected_link_requires_a_fresh_authorized_snapshot_and_a_live_epoch() {
    const SAME: &str = r#"{"folders":[{"id":"f","revision":1,"position":0,"name":"Shelf","department":null}],"items":[{"id":"guide","folderId":"f","revision":3,"title":"Guide","type":"Link","tags":[],"description":"","position":0,"created_at":0,"url":"https://manual.invalid/doc"}]}"#;
    const DIFFERENT: &str = r#"{"folders":[{"id":"f","revision":1,"position":0,"name":"Shelf","department":null}],"items":[{"id":"guide","folderId":"f","revision":3,"title":"Guide","type":"Link","tags":[],"description":"","position":0,"created_at":0,"url":"https://manual.invalid/new"}]}"#;
    let (s, server) = wire_fixture(vec![
        ("GET /api/resources", 200, SAME),
        ("GET /api/resources", 200, DIFFERENT),
        ("GET /api/resources", 200, r#"{"folders":[],"items":[]}"#),
        ("GET /api/resources", 403, r#"{"error":"FORBIDDEN"}"#),
        ("GET /api/resources", 200, SAME),
    ])
    .await;
    let original: Library = serde_json::from_str(SAME).unwrap();
    let open = || Work::OpenLink(SelectedLink::from_item(&original.items[0]).unwrap());
    let Reply::AuthorizedLink(_, url) = s.workspace(open()).await.unwrap() else {
        panic!("expected authorized link")
    };
    assert_eq!(url.as_str(), "https://manual.invalid/doc");
    for _ in 0..3 {
        assert!(
            s.workspace(open()).await.is_err(),
            "changed, missing and forbidden must never yield a launch"
        );
    }
    let current = std::cell::Cell::new(true);
    assert!(
        s.workspace_guarded(open(), || current.replace(false))
            .await
            .is_err(),
        "epoch invalidated during GET"
    );
    assert!(server.await.unwrap().iter().all(Vec::is_empty));
}

struct Server(Child);
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
async fn tls_fixture(root: &std::path::Path) -> (Server, u16) {
    let python = std::env::var_os("SHIFR_TEST_PYTHON").unwrap_or_else(|| "python".into());
    let server = Server(
        Command::new(python)
            .arg("ci/fixture.py")
            .env("SHIFR_FIXTURE_DIR", root)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let wait = Instant::now();
    let port = loop {
        if let Ok(txt) = std::fs::read_to_string(root.join("shifr-test-port"))
            && let Ok(port) = txt.parse::<u16>()
        {
            break port;
        }
        assert!(wait.elapsed() < Duration::from_secs(12), "fixture startup");
        tokio::time::sleep(Duration::from_millis(40)).await;
    };
    (server, port)
}

fn fixture_login(root: &std::path::Path, port: u16, nickname: &str, password: &str) -> Login {
    Login {
        address: format!("127.0.0.1:{port}"),
        nick: nickname.into(),
        password: password.into(),
        ca: Some(root.join("shifr-test-ca.crt")),
    }
}

#[tokio::test]
#[ignore = "requires Python aiohttp + trustme; see README"]
async fn workspace_crud_over_verified_tls_employee_credentials() {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message;
    async fn frame(socket: &mut crate::api::Socket) -> serde_json::Value {
        let message = tokio::time::timeout(Duration::from_secs(3), socket.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        serde_json::from_str(message.to_text().unwrap()).unwrap()
    }
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let (_server, port) = tls_fixture(root).await;
    let login =
        |nick: &str, password: &str| Session::login(fixture_login(root, port, nick, password));
    let admin = login("qa_user", "fixture-password").await.unwrap();
    let load_member = async || {
        let Reply::Roster(r) = admin.workspace(Work::Roster).await.unwrap() else {
            panic!("expected roster")
        };
        r.users
            .into_iter()
            .find(|u| u.nickname == "qa_member")
            .unwrap()
    };
    let original = load_member().await;
    let grant = account(Some(&original), "", "", "member", true, vec!["#ops".into()]).unwrap();
    admin.workspace(Work::Save(grant)).await.unwrap();
    let member = load_member().await;
    let first = login(&member.nickname, "fixture-password").await.unwrap();
    let second = login(&member.nickname, "fixture-password").await.unwrap();
    let mut chat = first.socket().await.unwrap();
    let ready = serde_json::json!({"type":"ready","nickname":member.nickname});
    assert_eq!(frame(&mut chat).await, ready);
    assert_eq!(second.user.role, "member");
    assert!(matches!(
        second.workspace(Work::Library).await.unwrap(),
        Reply::Library(_)
    ));
    assert_eq!(
        second
            .workspace(Work::Roster)
            .await
            .unwrap_err()
            .to_string(),
        crate::model::readable_error("FORBIDDEN")
    );

    let replacement = "fixture-новый credential!";
    // A conflicting edit containing a password must change neither the credential nor existing sessions.
    let stale = account(
        Some(&original),
        "",
        replacement,
        "moderator",
        false,
        vec!["#ops".into()],
    )
    .unwrap();
    assert_eq!(
        admin
            .workspace(Work::Save(stale))
            .await
            .unwrap_err()
            .to_string(),
        crate::model::readable_error("STALE_MEMBERSHIP")
    );
    first.verify_identity().await.unwrap();
    assert!(login(&member.nickname, replacement).await.is_err());
    // The password form was opened before the grant; it must not replace the new membership.
    let reset = account(
        Some(&original),
        "",
        replacement,
        &original.role,
        original.active != 0,
        original.departments.clone(),
    )
    .unwrap();
    admin.workspace(Work::Save(reset)).await.unwrap();
    let reject = async |password: &str| {
        let error = login(&member.nickname, password)
            .await
            .err()
            .expect("retired or blocked credential accepted");
        assert_eq!(
            error.to_string(),
            crate::model::readable_error("INVALID_CREDENTIALS")
        );
    };
    reject("fixture-password").await;
    for device in [&first, &second] {
        assert!(
            device
                .verify_identity()
                .await
                .unwrap_err()
                .is::<crate::api::SessionExpired>()
        );
    }
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(3), chat.next()).await,
        Ok(Some(Ok(Message::Close(_))))
    ));
    let fresh = login(&member.nickname, replacement).await.unwrap();
    fresh.verify_identity().await.unwrap();
    assert_eq!(fresh.user, first.user);
    assert!(fresh.directory().await.unwrap().contains("#general"));
    let mut fresh_chat = fresh.socket().await.unwrap();
    assert_eq!(frame(&mut fresh_chat).await, ready);
    fresh_chat
        .send(Message::text(r##"{"type":"join","channel":"#general"}"##))
        .await
        .unwrap();
    assert_eq!(frame(&mut fresh_chat).await["type"], "join");
    let names = frame(&mut fresh_chat).await;
    assert_eq!(names["type"], "names");
    assert_eq!(names["members"][0]["nickname"], member.nickname);
    let row = load_member().await;
    assert_eq!(
        (row.role.as_str(), row.active, &row.departments[..]),
        ("member", 1, &["#ops".to_owned()][..])
    );
    // Blocking and re-enabling with a blank password must keep the replacement credential.
    for active in [false, true] {
        let row = load_member().await;
        admin
            .workspace(Work::Save(
                account(
                    Some(&row),
                    "",
                    "",
                    &row.role,
                    active,
                    row.departments.clone(),
                )
                .unwrap(),
            ))
            .await
            .unwrap();
        if !active {
            reject(replacement).await;
        }
    }
    reject("fixture-password").await;
    login(&member.nickname, replacement)
        .await
        .unwrap()
        .verify_identity()
        .await
        .unwrap();
    admin.verify_identity().await.unwrap();
}

#[tokio::test]
#[ignore = "requires Python aiohttp + trustme; see README"]
async fn workspace_crud_over_verified_tls() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let (_server, port) = tls_fixture(root).await;
    let login = fixture_login(root, port, "qa_user", "fixture-password");
    let untrusted = Login {
        ca: None,
        ..fixture_login(root, port, "qa_user", "fixture-password")
    };
    assert!(
        Session::login(untrusted).await.is_err(),
        "never ignore certificate trust failures"
    );
    let s = Session::login(login).await.unwrap();
    macro_rules! read {
        ($call:expr,$variant:ident) => {
            match s.workspace($call).await.unwrap() {
                Reply::$variant(value) => value,
                _ => panic!("wrong reply"),
            }
        };
    }
    macro_rules! save {
        ($m:expr) => {
            assert!(matches!(
                s.workspace(Work::Save($m.unwrap())).await.unwrap(),
                Reply::Saved(..)
            ))
        };
    }
    // Do not change the actor's own memberships: that revokes its real session.
    save!(account(
        None,
        "seed_reader",
        "synthetic-test-only",
        "member",
        true,
        vec![]
    ));
    let roster = read!(Work::Roster, Roster);
    let uid = roster
        .users
        .iter()
        .find(|u| u.nickname == "seed_reader")
        .unwrap()
        .id
        .clone();
    save!(department(None, "Редакция", "editors", vec![uid.clone()]));
    let r = read!(Work::Roster, Roster);
    assert_eq!(r.members("#editors"), std::slice::from_ref(&uid));
    save!(account(
        None,
        "writer",
        "synthetic-test-only",
        "member",
        true,
        vec!["#editors".into()]
    ));
    let r = read!(Work::Roster, Roster);
    let user = r.users.iter().find(|u| u.nickname == "writer").unwrap();
    let editors = |r: &Roster| {
        r.snapshot(
            r.departments
                .iter()
                .find(|d| d.channel == "#editors")
                .unwrap(),
        )
    };
    let stale = department(Some(&editors(&r)), "Устарело", "", vec![]).unwrap();
    // A membership form can outlive an independent role/activation change.
    save!(account(
        Some(user),
        "",
        "",
        "moderator",
        false,
        user.departments.clone()
    ));
    save!(account(
        Some(user),
        "",
        "",
        &user.role,
        user.active != 0,
        vec!["#ops".into()]
    ));
    assert_eq!(
        s.workspace(Work::Save(stale))
            .await
            .unwrap_err()
            .to_string(),
        crate::model::readable_error("STALE_MEMBERSHIP")
    );
    let r = read!(Work::Roster, Roster);
    let writer = r.users.iter().find(|u| u.id == user.id).unwrap();
    assert_eq!((&*writer.role, writer.active), ("moderator", 0));
    assert_eq!(writer.departments, ["#ops"]);
    let before = editors(&r);
    assert_eq!(before.members, std::slice::from_ref(&uid));
    assert_eq!(
        before.department.name, "Редакция",
        "stale combined edit was not atomic"
    );
    let peer = Session::login(fixture_login(root, port, "qa_user", "fixture-password"))
        .await
        .unwrap();
    let seed = r.users.iter().find(|u| u.id == uid).unwrap();
    save!(account(
        Some(seed),
        "",
        "",
        "member",
        true,
        vec!["#editors".into(), "#ops".into()]
    ));
    let reader = Session::login(fixture_login(
        root,
        port,
        "seed_reader",
        "synthetic-test-only",
    ))
    .await
    .unwrap();
    // Adding someone else must not rewrite this employee's department list or revoke their cookie.
    save!(department(
        Some(&before),
        &before.department.name,
        "",
        vec![uid.clone(), writer.id.clone()]
    ));
    let r = read!(Work::Roster, Roster);
    assert_eq!(
        r.users.iter().find(|u| u.id == uid).unwrap().departments,
        ["#editors", "#ops"]
    );
    reader.verify_identity().await.unwrap();
    let before = editors(&r);
    // Two open forms: a peer renames, then a stale form replaces only the membership.
    let remove_reader = department(Some(&before), &before.department.name, "", vec![]);
    let rename = department(Some(&before), "Редакторы", "", before.members.clone()).unwrap();
    peer.workspace(Work::Save(rename)).await.unwrap();
    reader.verify_identity().await.unwrap(); // A pure rename must not revoke a member.
    save!(remove_reader);
    let after = editors(&read!(Work::Roster, Roster));
    assert_eq!(after.department.name, "Редакторы");
    assert!(after.members.is_empty());
    assert!(
        reader
            .verify_identity()
            .await
            .unwrap_err()
            .is::<crate::api::SessionExpired>()
    );
    // Reverse the order: a name-only form must neither check nor replace newer members.
    let rename_only = department(Some(&after), "Методисты", "", after.members.clone());
    let restore = department(Some(&after), &after.department.name, "", vec![uid.clone()]).unwrap();
    peer.workspace(Work::Save(restore)).await.unwrap();
    save!(rename_only);
    let final_department = editors(&read!(Work::Roster, Roster));
    assert_eq!(final_department.department.name, "Методисты");
    assert_eq!(final_department.members, [uid]);
    let deps = s.directory().await.unwrap().departments.unwrap();
    save!(room(
        "Проект",
        "project",
        "channel",
        Some("#editors"),
        &deps
    ));
    assert!(s.directory().await.unwrap().contains("#project"));
    let audit = read!(Work::Audit(None), Audit);
    assert_eq!(audit.entries[0].action, "auth.login");
    assert_eq!(
        read!(Work::Audit(audit.next), Audit).entries[0].action,
        "room.create"
    );
    save!(folder(None, "Проект", "1", Some("#editors"), &deps));
    let lib = read!(Work::Library, Library);
    let f = lib.folders.iter().find(|f| f.name == "Проект").unwrap();
    let tags = [
        "Research, Development",
        "QA",
        "QA",
        "qa",
        r#"[Б]; R&D! \ "docs""#,
    ];
    let tag_input = serde_json::to_string(&tags).unwrap();
    let fields = ItemFields {
        title: "Руководство",
        description: "Для проекта",
        category: "Шаблон",
        tags: &tag_input,
        position: "2",
    };
    save!(item(
        None,
        f,
        &fields,
        Source::Link("https://manual.invalid/doc".into())
    ));
    let lib = read!(Work::Library, Library);
    let it = &lib.items[0];
    assert_eq!(it.url.as_deref(), Some("https://manual.invalid/doc"));
    assert_eq!(it.tags, tags);
    let displayed = it.editor_tags();
    let updated = ItemFields {
        description: "Изменено только описание",
        tags: &displayed,
        ..fields
    };
    save!(item(
        Some(it),
        f,
        &updated,
        Source::Link(it.url.clone().unwrap())
    ));
    let lib = read!(Work::Library, Library);
    let it = &lib.items[0];
    assert_eq!(it.tags, tags);
    assert_eq!(it.description, updated.description);
    let local = root.join("файл.bin");
    std::fs::write(&local, b"bytes\0test").unwrap();
    save!(item(Some(it), f, &fields, Source::Upload(local.clone())));
    let lib = read!(Work::Library, Library);
    let it = &lib.items[0];
    let file = it.file.as_ref().unwrap();
    let dest = root.join("download.bin");
    s.workspace(Work::Download(file.id.clone(), dest.clone()))
        .await
        .unwrap();
    assert_eq!(std::fs::read(dest).unwrap(), b"bytes\0test");
    let other = &lib.folders[0];
    save!(item(Some(it), other, &fields, Source::Keep));
    let lib = read!(Work::Library, Library);
    let moved = &lib.items[0];
    assert_eq!(moved.folder, other.id);
    assert_eq!(moved.file.as_ref().unwrap().id, file.id);
    save!(folder(Some(f), "Архив", "2", Some("global"), &deps));
    assert!(
        s.workspace(Work::Save(
            item(Some(moved), f, &fields, Source::Upload(local)).unwrap()
        ))
        .await
        .is_err()
    );
    // A prior confirmation cannot delete a renamed folder or a moved item.
    for (group, id, revision) in [
        (Group::Item, &it.id, it.revision),
        (Group::Folder, &f.id, f.revision),
    ] {
        let err = s
            .workspace(Work::Save(remove(group, id, revision).unwrap()))
            .await
            .unwrap_err();
        assert_eq!(
            err.to_string(),
            crate::model::readable_error("STALE_RESOURCE")
        );
    }
    let lib = read!(Work::Library, Library);
    let latest = lib.items.iter().find(|it| it.id == moved.id).unwrap();
    assert_eq!(latest.file.as_ref().unwrap().id, file.id);
    let latest_folder = lib.folders.iter().find(|row| row.id == f.id).unwrap();
    assert_eq!(latest_folder.name, "Архив");
    save!(remove(Group::Item, &latest.id, latest.revision));
    save!(remove(
        Group::Folder,
        &latest_folder.id,
        latest_folder.revision
    ));
    let lib = read!(Work::Library, Library);
    assert!(lib.items.is_empty() && lib.folders.iter().all(|v| v.id != f.id));
    s.logout().await.unwrap();
}
