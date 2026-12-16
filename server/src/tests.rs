//! Negative-path coverage for authorization, membership and append.
use super::*;
use axum::{
    body::{Body, to_bytes},
    http::Request,
};
use serde_json::{Value, json};
use std::path::PathBuf;
use tower::ServiceExt;

const SHARE: &str = "0123456789abcdef0123456789abcdef";
const FOLDER: &str = "fedcba9876543210fedcba9876543210";
const OP: &str = "11111111111111111111111111111111";
const OTHER_OP: &str = "22222222222222222222222222222222";
const MEMBER: &str = "33333333333333333333333333333333";
const SECOND: &str = "44444444444444444444444444444444";

fn hash(token: &str) -> String {
    crate::backup::hex(&Sha256::digest(token.as_bytes()))
}

struct Fixture {
    dir: PathBuf,
}

impl Fixture {
    fn new(grants: &Value) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "cairn-server-test-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let fixture = Self { dir };
        fixture.write(grants);
        fixture
    }

    fn grants(&self) -> PathBuf {
        self.dir.join("grants.json")
    }

    /// Replace the grants file atomically, as pair.py does.
    fn write(&self, grants: &Value) {
        let staged = self.dir.join("grants.json.new");
        std::fs::write(&staged, serde_json::to_vec(grants).unwrap()).unwrap();
        std::fs::rename(staged, self.grants()).unwrap();
    }

    fn router(&self) -> Router {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(
            "CREATE TABLE ops (
              share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
              envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)
            ) STRICT;",
        )
        .unwrap();
        initialize(&db).unwrap();
        router(Arc::new(Server::new(self.grants(), db)))
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn standard() -> Value {
    json!([
        {"share": SHARE, "token_hash": hash("writer"), "write": true},
        {"share": SHARE, "token_hash": hash("reader"), "write": false},
        {"share": FOLDER, "token_hash": hash("owner"), "write": true, "folder_only": true, "owner": true},
    ])
}

struct Reply {
    status: Status,
    headers: HeaderMap,
    body: Vec<u8>,
}

impl Reply {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap()
    }
}

async fn send(app: &Router, request: Request<Body>) -> Reply {
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let body = to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap()
        .to_vec();
    Reply {
        status,
        headers,
        body,
    }
}

fn put_op(share: &str, id: &str, token: &str) -> axum::http::request::Builder {
    Request::put(format!("/v1/shares/{share}/ops/{id}"))
        .header(AUTHORIZATION, format!("Bearer {token}"))
}

async fn append_op(app: &Router, id: &str, body: &[u8], expected: Option<&str>) -> Reply {
    let mut request = put_op(SHARE, id, "writer");
    if let Some(expected) = expected {
        request = request.header("x-cairn-expected", expected);
    }
    send(app, request.body(Body::from(body.to_vec())).unwrap()).await
}

fn members(token: &str, change: Option<Value>) -> Request<Body> {
    let builder = Request::builder()
        .uri(format!("/v1/shares/{FOLDER}/members"))
        .header(AUTHORIZATION, format!("Bearer {token}"));
    match change {
        None => builder.method("GET").body(Body::empty()).unwrap(),
        Some(change) => builder
            .method("POST")
            .header("content-type", "application/json")
            .body(Body::from(change.to_string()))
            .unwrap(),
    }
}

fn bundle() -> String {
    "w".repeat(48)
}

// --- load_grants rejection cases ---

fn rejects(grants: Value) {
    let fixture = Fixture::new(&grants);
    assert!(load_grants(&fixture.grants()).is_err(), "accepted {grants}");
}

#[test]
fn load_grants_accepts_standard_file() {
    let fixture = Fixture::new(&standard());
    assert_eq!(load_grants(&fixture.grants()).unwrap().len(), 3);
}

#[test]
fn load_grants_rejects_bad_share_ids() {
    for share in [
        "",
        "0123",
        "0123456789ABCDEF0123456789ABCDEF",
        "g123456789abcdef0123456789abcdef",
    ] {
        rejects(json!([{"share": share, "token_hash": hash("a"), "write": true}]));
    }
}

#[test]
fn load_grants_rejects_bad_token_hashes() {
    for token_hash in [
        String::new(),
        "ab".repeat(16),
        hash("a").to_uppercase(),
        format!("{}z", &hash("a")[1..]),
    ] {
        rejects(json!([{"share": SHARE, "token_hash": token_hash, "write": true}]));
    }
}

#[test]
fn load_grants_rejects_duplicate_token_hashes() {
    rejects(json!([
        {"share": SHARE, "token_hash": hash("a"), "write": true},
        {"share": FOLDER, "token_hash": hash("a"), "write": false},
    ]));
}

#[test]
fn load_grants_enforces_owner_rules() {
    // Owners must be folder-only writers and the only grant on their share.
    rejects(json!([{"share": FOLDER, "token_hash": hash("o"), "write": true, "owner": true}]));
    rejects(
        json!([{"share": FOLDER, "token_hash": hash("o"), "write": false, "folder_only": true, "owner": true}]),
    );
    rejects(json!([
        {"share": FOLDER, "token_hash": hash("o"), "write": true, "folder_only": true, "owner": true},
        {"share": FOLDER, "token_hash": hash("x"), "write": false},
    ]));
}

#[test]
fn load_grants_rejects_unknown_fields_and_malformed_json() {
    rejects(json!([{"share": SHARE, "token_hash": hash("a"), "write": true, "admin": true}]));
    let fixture = Fixture::new(&standard());
    std::fs::write(fixture.grants(), b"[{").unwrap();
    assert!(load_grants(&fixture.grants()).is_err());
}

// --- grants cache ---

#[tokio::test]
async fn grants_reload_after_replacement_and_fail_closed() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let read = || {
        Request::get(format!("/v1/shares/{SHARE}/next/start"))
            .header(AUTHORIZATION, "Bearer reader")
            .body(Body::empty())
            .unwrap()
    };
    assert_eq!(send(&app, read()).await.status, Status::NO_CONTENT);

    // Revoking the reader takes effect on the next request.
    fixture.write(&json!([{"share": SHARE, "token_hash": hash("writer"), "write": true}]));
    assert_eq!(send(&app, read()).await.status, Status::FORBIDDEN);

    // A malformed replacement never revives the cached grants.
    fixture.write(&standard());
    assert_eq!(send(&app, read()).await.status, Status::NO_CONTENT);
    std::fs::write(fixture.dir.join("grants.json.new"), b"not json").unwrap();
    std::fs::rename(fixture.dir.join("grants.json.new"), fixture.grants()).unwrap();
    assert_eq!(send(&app, read()).await.status, Status::SERVICE_UNAVAILABLE);
    std::fs::remove_file(fixture.grants()).unwrap();
    assert_eq!(send(&app, read()).await.status, Status::SERVICE_UNAVAILABLE);
}

// --- request validation and headers ---

#[tokio::test]
async fn malformed_share_ids_are_rejected() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    for share in [
        "nothex",
        "0123456789ABCDEF0123456789ABCDEF",
        "0123456789abcdef0123456789abcde",
    ] {
        let reply = send(
            &app,
            Request::get(format!("/v1/shares/{share}/next/start"))
                .header(AUTHORIZATION, "Bearer reader")
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(reply.status, Status::BAD_REQUEST, "{share}");
        let reply = send(&app, members_for(share)).await;
        assert_eq!(reply.status, Status::BAD_REQUEST, "{share}");
    }
}

fn members_for(share: &str) -> Request<Body> {
    Request::get(format!("/v1/shares/{share}/members"))
        .header(AUTHORIZATION, "Bearer owner")
        .body(Body::empty())
        .unwrap()
}

#[tokio::test]
async fn every_response_is_no_store() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let replies = [
        append_op(&app, OP, &[7; 28], None).await,
        send(&app, members("owner", None)).await,
        send(
            &app,
            members(
                "owner",
                Some(json!({"action": "bogus", "id": MEMBER, "version": 0})),
            ),
        )
        .await,
        send(
            &app,
            put_op(SHARE, OP, "nobody")
                .body(Body::from(vec![1; 28]))
                .unwrap(),
        )
        .await,
        send(&app, Request::get("/healthz").body(Body::empty()).unwrap()).await,
        send(&app, Request::get("/nowhere").body(Body::empty()).unwrap()).await,
        send(
            &app,
            Request::post(format!("/v1/shares/{SHARE}/next/start"))
                .body(Body::empty())
                .unwrap(),
        )
        .await,
        send(
            &app,
            put_op(SHARE, OP, "writer")
                .body(Body::from(vec![0; 2 * 1024 * 1024]))
                .unwrap(),
        )
        .await,
    ];
    for reply in replies {
        assert_eq!(
            reply
                .headers
                .get(CACHE_CONTROL)
                .map(|v| v.to_str().unwrap()),
            Some("no-store"),
            "status {}",
            reply.status
        );
    }
}

#[tokio::test]
async fn health_reports_readiness() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let health = || Request::get("/healthz").body(Body::empty()).unwrap();
    assert_eq!(send(&app, health()).await.status, Status::OK);
    std::fs::write(fixture.grants(), b"[").unwrap();
    assert_eq!(
        send(&app, health()).await.status,
        Status::SERVICE_UNAVAILABLE
    );
}

// --- append idempotency and preconditions ---

#[tokio::test]
async fn append_replays_and_conflicts() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let first = append_op(&app, OP, &[1; 28], Some("start")).await;
    assert_eq!(
        (first.status, first.body.as_slice()),
        (Status::OK, &b"1"[..])
    );

    // A lost acknowledgment replays identically, even with a now-stale precondition.
    let replay = append_op(&app, OP, &[1; 28], Some("start")).await;
    assert_eq!(
        (replay.status, replay.body.as_slice()),
        (Status::OK, &b"1"[..])
    );

    // Reusing the ID with different bytes is a conflict.
    assert_eq!(
        append_op(&app, OP, &[2; 28], None).await.status,
        Status::CONFLICT
    );

    // A new operation whose expected head moved on fails its precondition.
    assert_eq!(
        append_op(&app, OTHER_OP, &[3; 28], Some("start"))
            .await
            .status,
        Status::PRECONDITION_FAILED
    );
    let second = append_op(&app, OTHER_OP, &[3; 28], Some(OP)).await;
    assert_eq!(
        (second.status, second.body.as_slice()),
        (Status::OK, &b"2"[..])
    );

    // An unknown anchor is a conflict, short bodies and bad IDs are malformed.
    let unknown = send(
        &app,
        put_op(SHARE, MEMBER, "writer")
            .header("x-cairn-after", SECOND)
            .body(Body::from(vec![4; 28]))
            .unwrap(),
    )
    .await;
    assert_eq!(unknown.status, Status::CONFLICT);
    assert_eq!(
        append_op(&app, MEMBER, &[4; 27], None).await.status,
        Status::BAD_REQUEST
    );
    assert_eq!(
        append_op(&app, "start", &[4; 28], None).await.status,
        Status::BAD_REQUEST
    );
}

#[tokio::test]
async fn append_requires_write_access() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let reader = put_op(SHARE, OP, "reader")
        .body(Body::from(vec![1; 28]))
        .unwrap();
    assert_eq!(send(&app, reader).await.status, Status::FORBIDDEN);
    let anonymous = Request::put(format!("/v1/shares/{SHARE}/ops/{OP}"))
        .body(Body::from(vec![1; 28]))
        .unwrap();
    assert_eq!(send(&app, anonymous).await.status, Status::UNAUTHORIZED);
}

// --- membership ---

async fn invite(app: &Router, id: &str, ticket: &str, version: i64) -> Status {
    let change = json!({
        "action": "invite", "id": id, "version": version, "label": "Phone",
        "role": "editor", "ticket": hash(ticket), "wrapped": {id: bundle()},
    });
    send(app, members("owner", Some(change))).await.status
}

async fn claim(app: &Router, id: &str, ticket: &str, device: &str) -> Status {
    let change = json!({"action": "claim", "id": id, "device": hash(device)});
    send(app, members(ticket, Some(change))).await.status
}

#[tokio::test]
async fn stale_epoch_reports_the_current_epoch() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let folder_read = |epoch: Option<&str>| {
        let mut request = Request::get(format!("/v1/shares/{FOLDER}/next/start"))
            .header(AUTHORIZATION, "Bearer owner")
            .header("x-cairn-scope", "folder");
        if let Some(epoch) = epoch {
            request = request.header("x-cairn-epoch", epoch);
        }
        request.body(Body::empty()).unwrap()
    };
    for epoch in [None, Some("1"), Some("nope")] {
        let reply = send(&app, folder_read(epoch)).await;
        assert_eq!(reply.status, Status::PRECONDITION_FAILED);
        let body = reply.json();
        assert_eq!(body["error"], "stale_epoch");
        assert_eq!(body["epoch"], 0);
    }
    assert_eq!(
        send(&app, folder_read(Some("0"))).await.status,
        Status::NO_CONTENT
    );
}

#[tokio::test]
async fn revoke_missing_a_bundle_commits_nothing() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    assert_eq!(
        invite(&app, MEMBER, "ticket-a", 0).await,
        Status::NO_CONTENT
    );
    assert_eq!(
        invite(&app, SECOND, "ticket-b", 1).await,
        Status::NO_CONTENT
    );

    // Revoking MEMBER must rewrap SECOND; omitting its bundle rolls back the rotation.
    let partial = json!({"action": "revoke", "id": MEMBER, "version": 2, "wrapped": {}});
    assert_eq!(
        send(&app, members("owner", Some(partial))).await.status,
        Status::BAD_REQUEST
    );
    let report = send(&app, members("owner", None)).await.json();
    assert_eq!(
        (report["epoch"].as_i64(), report["version"].as_i64()),
        (Some(0), Some(2))
    );
    assert_eq!(report["members"].as_array().unwrap().len(), 2);

    let complete =
        json!({"action": "revoke", "id": MEMBER, "version": 2, "wrapped": {SECOND: bundle()}});
    assert_eq!(
        send(&app, members("owner", Some(complete))).await.status,
        Status::NO_CONTENT
    );
    let report = send(&app, members("owner", None)).await.json();
    assert_eq!(
        (report["epoch"].as_i64(), report["version"].as_i64()),
        (Some(1), Some(3))
    );
    assert_eq!(report["members"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn owner_changes_need_the_current_version() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    assert_eq!(
        invite(&app, MEMBER, "ticket-a", 0).await,
        Status::NO_CONTENT
    );
    assert_eq!(
        invite(&app, SECOND, "ticket-b", 0).await,
        Status::PRECONDITION_FAILED
    );
    // Only the owner may invite.
    let change = json!({"action": "role", "id": MEMBER, "version": 1, "role": "viewer"});
    assert_eq!(
        send(&app, members("ticket-a", Some(change))).await.status,
        Status::FORBIDDEN
    );
}

#[tokio::test]
async fn claims_distinguish_conflicts_from_refusals() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    assert_eq!(
        invite(&app, MEMBER, "ticket-a", 0).await,
        Status::NO_CONTENT
    );
    assert_eq!(
        invite(&app, SECOND, "ticket-b", 1).await,
        Status::NO_CONTENT
    );
    assert_eq!(
        claim(&app, MEMBER, "ticket-a", "phone").await,
        Status::NO_CONTENT
    );
    // A ticket works once.
    assert_eq!(
        claim(&app, MEMBER, "ticket-a", "laptop").await,
        Status::FORBIDDEN
    );
    // One device cannot hold two memberships. The refusal looks like any other
    // failed claim, so it does not reveal that the device is a member elsewhere.
    assert_eq!(
        claim(&app, SECOND, "ticket-b", "phone").await,
        Status::FORBIDDEN
    );
    // The invitation is still open for a fresh device.
    assert_eq!(
        claim(&app, SECOND, "ticket-b", "tablet").await,
        Status::NO_CONTENT
    );
    // Duplicate invitations are a genuine conflict.
    assert_eq!(invite(&app, MEMBER, "ticket-c", 4).await, Status::CONFLICT);
}

#[test]
fn storage_failures_are_not_conflicts() {
    let db = Connection::open_in_memory().unwrap();
    let missing = db.execute("UPDATE nowhere SET x=1", []).unwrap_err();
    assert_eq!(membership::conflict(missing), Status::INTERNAL_SERVER_ERROR);
    db.execute_batch("CREATE TABLE t (x TEXT UNIQUE); INSERT INTO t VALUES('a');")
        .unwrap();
    let duplicate = db.execute("INSERT INTO t VALUES('a')", []).unwrap_err();
    assert_eq!(membership::conflict(duplicate), Status::CONFLICT);
    db.execute_batch("CREATE TABLE c (x INTEGER PRIMARY KEY, y TEXT NOT NULL CHECK(y <> 'bad'))")
        .unwrap();
    db.execute("INSERT INTO c VALUES(1, 'ok')", []).unwrap();
    let key = db.execute("INSERT INTO c VALUES(1, 'ok')", []).unwrap_err();
    assert_eq!(membership::conflict(key), Status::CONFLICT);
    for statement in [
        "INSERT INTO c VALUES(2, NULL)",
        "INSERT INTO c VALUES(3, 'bad')",
    ] {
        let err = db.execute(statement, []).unwrap_err();
        assert_eq!(
            membership::conflict(err),
            Status::INTERNAL_SERVER_ERROR,
            "{statement}"
        );
    }
}

#[tokio::test]
async fn stale_epoch_is_hidden_from_unauthorized_callers() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    for (token, status) in [
        (None, Status::UNAUTHORIZED),
        (Some("stranger"), Status::FORBIDDEN),
    ] {
        let mut request = Request::get(format!("/v1/shares/{FOLDER}/next/start"))
            .header("x-cairn-scope", "folder")
            .header("x-cairn-epoch", "9");
        if let Some(token) = token {
            request = request.header(AUTHORIZATION, format!("Bearer {token}"));
        }
        let reply = send(&app, request.body(Body::empty()).unwrap()).await;
        assert_eq!(reply.status, status);
        assert!(reply.body.is_empty());
    }
}

fn database() -> Connection {
    let db = Connection::open_in_memory().unwrap();
    db.execute_batch(
        "CREATE TABLE ops (
          share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
          envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)
        ) STRICT;",
    )
    .unwrap();
    initialize(&db).unwrap();
    db
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[expect(
    clippy::await_holding_lock,
    reason = "the test holds the database lock on purpose to queue a request behind it"
)]
async fn requests_queued_behind_the_database_see_revocations() {
    let fixture = Fixture::new(&standard());
    let server = Arc::new(Server::new(fixture.grants(), database()));
    let app = router(server.clone());

    // Hold the database while a reader's request loads the current grants and queues.
    let held = server.db.lock().unwrap();
    let request = tokio::spawn({
        let app = app.clone();
        async move {
            let read = Request::get(format!("/v1/shares/{SHARE}/next/start"))
                .header(AUTHORIZATION, "Bearer reader")
                .body(Body::empty())
                .unwrap();
            send(&app, read).await.status
        }
    });
    for _ in 0..200 {
        if server.grants.lock().unwrap().is_some() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    assert!(
        server.grants.lock().unwrap().is_some(),
        "request never loaded grants"
    );

    // Revoke the reader while it waits, then release the database.
    fixture.write(&json!([{"share": SHARE, "token_hash": hash("writer"), "write": true}]));
    drop(held);
    assert_eq!(request.await.unwrap(), Status::FORBIDDEN);
}

#[tokio::test]
async fn health_needs_the_application_tables() {
    let fixture = Fixture::new(&standard());
    let db = Connection::open_in_memory().unwrap();
    membership::initialize(&db).unwrap();
    let app = router(Arc::new(Server::new(fixture.grants(), db)));
    let reply = send(&app, Request::get("/healthz").body(Body::empty()).unwrap()).await;
    assert_eq!(reply.status, Status::SERVICE_UNAVAILABLE);
}

#[tokio::test]
async fn invitation_labels_refuse_control_and_bidi_characters() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let mut version = 0;
    for (label, status) in [
        ("Phone", Status::NO_CONTENT),
        ("Ana\u{202E}enohP", Status::BAD_REQUEST),
        ("\u{2067}Laptop\u{2069}", Status::BAD_REQUEST),
        ("Tab\there", Status::BAD_REQUEST),
        ("Téléphone 山", Status::NO_CONTENT),
    ] {
        let id = format!("{:032x}", version + 1);
        let change = json!({
            "action": "invite", "id": id, "version": version, "label": label,
            "role": "viewer", "ticket": hash(&format!("t{version}")), "wrapped": {id.clone(): bundle()},
        });
        assert_eq!(
            send(&app, members("owner", Some(change))).await.status,
            status,
            "{label:?}"
        );
        if status == Status::NO_CONTENT {
            version += 1;
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[expect(
    clippy::await_holding_lock,
    reason = "the test holds the database lock on purpose to fill the queue"
)]
async fn excess_requests_are_shed_but_health_is_not() {
    let fixture = Fixture::new(&standard());
    let mut server = Server::new(fixture.grants(), database());
    server.slots = Arc::new(tokio::sync::Semaphore::new(2));
    let slots = server.slots.clone();
    let server = Arc::new(server);
    let app = router(server.clone());
    let read = || {
        Request::get(format!("/v1/shares/{SHARE}/next/start"))
            .header(AUTHORIZATION, "Bearer reader")
            .body(Body::empty())
            .unwrap()
    };
    // Fill both slots with requests waiting on the held database.
    let held = server.db.lock().unwrap();
    let queued: Vec<_> = (0..2)
        .map(|_| {
            let app = app.clone();
            let request = read();
            tokio::spawn(async move { send(&app, request).await.status })
        })
        .collect();
    for _ in 0..400 {
        if slots.available_permits() == 0 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    assert_eq!(slots.available_permits(), 0, "queue never filled");

    let shed = send(&app, read()).await;
    assert_eq!(shed.status, Status::SERVICE_UNAVAILABLE);
    assert_eq!(
        shed.headers.get(CACHE_CONTROL).map(|v| v.to_str().unwrap()),
        Some("no-store")
    );
    drop(held);
    for request in queued {
        assert_eq!(request.await.unwrap(), Status::NO_CONTENT);
    }
    assert_eq!(slots.available_permits(), 2);
    // Health probes bypass the limit.
    let _full: Vec<_> = (0..2)
        .map(|_| slots.clone().try_acquire_owned().unwrap())
        .collect();
    let health = send(&app, Request::get("/healthz").body(Body::empty()).unwrap()).await;
    assert_eq!(health.status, Status::OK);
}

#[test]
fn startup_refuses_shared_grants() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = Fixture::new(&standard());
    let set = |mode| {
        std::fs::set_permissions(fixture.grants(), std::fs::Permissions::from_mode(mode)).unwrap();
    };
    set(0o600);
    assert!(private_grants(&fixture.grants()).is_ok());
    set(0o400);
    assert!(private_grants(&fixture.grants()).is_ok());
    for mode in [0o644, 0o640, 0o604, 0o620] {
        set(mode);
        assert!(private_grants(&fixture.grants()).is_err(), "{mode:o}");
    }
}

#[tokio::test]
async fn private_pairing_tracks_issuing_grant() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let issue = |share, token, child| {
        Request::put(format!(
            "/v1/shares/{share}/private-devices/{}",
            hash(child)
        ))
        .header(AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::empty())
        .unwrap()
    };
    for (share, token) in [(SHARE, "reader"), (FOLDER, "owner"), (FOLDER, "writer")] {
        assert_eq!(
            send(&app, issue(share, token, "phone")).await.status,
            Status::FORBIDDEN
        );
    }
    assert_eq!(
        send(&app, issue(SHARE, "writer", "phone")).await.status,
        Status::NO_CONTENT
    );
    assert_eq!(
        send(&app, issue(SHARE, "phone", "tablet")).await.status,
        Status::FORBIDDEN
    );
    let read = || {
        Request::get(format!("/v1/shares/{SHARE}/next/start"))
            .header(AUTHORIZATION, "Bearer phone")
            .body(Body::empty())
            .unwrap()
    };
    assert!(send(&app, read()).await.status.is_success());
    fixture.write(&json!([]));
    assert_eq!(send(&app, read()).await.status, Status::FORBIDDEN);
    // Restoring the issuing grant, as a stale `pair.py export` would, does not
    // revive the devices it paired; they must be paired again.
    fixture.write(&standard());
    assert_eq!(send(&app, read()).await.status, Status::FORBIDDEN);
    assert_eq!(
        send(&app, issue(SHARE, "writer", "phone")).await.status,
        Status::NO_CONTENT
    );
    assert!(send(&app, read()).await.status.is_success());
    // A health probe that is the only request to see the grant missing counts too.
    fixture.write(&json!([]));
    let probe = send(&app, Request::get("/healthz").body(Body::empty()).unwrap()).await;
    assert_eq!(probe.status, Status::OK);
    fixture.write(&standard());
    assert_eq!(send(&app, read()).await.status, Status::FORBIDDEN);
}

/// A request body that never sends a byte, like a client trickling an upload.
struct Stalled;

impl http_body::Body for Stalled {
    type Data = axum::body::Bytes;
    type Error = std::convert::Infallible;
    fn poll_frame(
        self: std::pin::Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Result<http_body::Frame<Self::Data>, Self::Error>>> {
        std::task::Poll::Pending
    }
}

#[tokio::test]
async fn strangers_and_slow_bodies_never_hold_slots() {
    let fixture = Fixture::new(&standard());
    let mut server = Server::new(fixture.grants(), database());
    server.slots = Arc::new(tokio::sync::Semaphore::new(1));
    server.body_timeout = std::time::Duration::from_millis(200);
    let server = Arc::new(server);
    let app = router(server.clone());
    let stalled = |token: &str| put_op(SHARE, OP, token).body(Body::new(Stalled)).unwrap();
    let within = |reply| tokio::time::timeout(std::time::Duration::from_secs(5), reply);
    // Unknown credentials are refused from headers alone, before any body byte.
    for (token, status) in [("stranger", Status::FORBIDDEN), ("", Status::FORBIDDEN)] {
        let reply = within(send(&app, stalled(token)))
            .await
            .expect("refused at once");
        assert_eq!(reply.status, status, "{token:?}");
    }
    let anonymous = Request::put(format!("/v1/shares/{SHARE}/ops/{OP}"))
        .body(Body::new(Stalled))
        .unwrap();
    assert_eq!(
        within(send(&app, anonymous)).await.unwrap().status,
        Status::UNAUTHORIZED
    );
    // A known credential that stalls its body loses the slot after the timeout.
    let reply = within(send(&app, stalled("writer")))
        .await
        .expect("timed out");
    assert_eq!(reply.status, Status::REQUEST_TIMEOUT);
    assert_eq!(server.slots.available_permits(), 1);
    assert_eq!(server.requests.held(&hash("writer")), 0);
    assert_eq!(append_op(&app, OP, &[7; 40], None).await.status, Status::OK);
}

#[tokio::test]
async fn one_credential_cannot_take_every_slot() {
    let fixture = Fixture::new(&standard());
    let server = Arc::new(Server::new(fixture.grants(), database()));
    let app = router(server.clone());
    let held: Vec<_> = (0..PER_CREDENTIAL)
        .map(|_| {
            server
                .requests
                .try_acquire(&hash("reader"), PER_CREDENTIAL)
                .unwrap()
        })
        .collect();
    let read = |token: &str| {
        Request::get(format!("/v1/shares/{SHARE}/next/start"))
            .header(AUTHORIZATION, format!("Bearer {token}"))
            .body(Body::empty())
            .unwrap()
    };
    assert_eq!(
        send(&app, read("reader")).await.status,
        Status::TOO_MANY_REQUESTS
    );
    assert_eq!(send(&app, read("writer")).await.status, Status::NO_CONTENT);
    drop(held);
    assert_eq!(send(&app, read("reader")).await.status, Status::NO_CONTENT);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sockets_are_capped_per_credential_and_share_and_shed_commands() {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::{self, Message, client::IntoClientRequest};
    let fixture = Fixture::new(&standard());
    let server = Arc::new(Server::new(fixture.grants(), database()));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(axum::serve(listener, router(server.clone())).into_future());
    let room = "ab".repeat(32);
    let connect = |token: &str| {
        let mut request = format!("ws://{address}/v1/shares/{SHARE}/live/{room}/socket")
            .into_client_request()
            .unwrap();
        request
            .headers_mut()
            .insert(AUTHORIZATION, format!("Bearer {token}").parse().unwrap());
        tokio_tungstenite::connect_async(request)
    };
    let refused = |result: Result<_, tungstenite::Error>| match result {
        Err(tungstenite::Error::Http(response)) => response.status(),
        Err(other) => panic!("unexpected error {other}"),
        Ok(_) => panic!("socket opened"),
    };

    // One credential at its cap is refused while another still connects.
    let events = &server.events;
    let full: Vec<_> = (0..socket::SOCKETS_PER_CREDENTIAL)
        .map(|_| {
            events
                .credentials
                .try_acquire(&hash("reader"), socket::SOCKETS_PER_CREDENTIAL)
                .unwrap()
        })
        .collect();
    assert_eq!(refused(connect("reader").await), Status::TOO_MANY_REQUESTS);
    let (mut socket, _) = connect("writer")
        .await
        .expect("another credential connects");
    drop(full);

    // A pull reply carries the page as JSON data.
    socket
        .send(Message::text(r#"{"action":"pull","after":0}"#))
        .await
        .unwrap();
    let reply: Value = match socket.next().await.unwrap().unwrap() {
        Message::Text(text) => serde_json::from_str(&text).unwrap(),
        other => panic!("unexpected frame {other:?}"),
    };
    assert_eq!(reply["status"], 200);
    assert_eq!(reply["role"], "editor");
    assert_eq!(reply["data"]["head"], 0);
    assert!(reply["data"]["ops"].as_array().unwrap().is_empty());

    // Socket commands are shed like HTTP requests when every slot is taken.
    let slots: Vec<_> = (0..IN_FLIGHT)
        .map(|_| server.slots.clone().try_acquire_owned().unwrap())
        .collect();
    socket
        .send(Message::text(r#"{"action":"pull","after":0}"#))
        .await
        .unwrap();
    let reply: Value = match socket.next().await.unwrap().unwrap() {
        Message::Text(text) => serde_json::from_str(&text).unwrap(),
        other => panic!("unexpected frame {other:?}"),
    };
    assert_eq!(reply, json!({"status": 503}));
    drop(slots);

    // A share at its cap refuses every further credential.
    let full: Vec<_> = (0..socket::SOCKETS_PER_SHARE - 1)
        .map(|_| {
            events
                .shares
                .try_acquire(SHARE, socket::SOCKETS_PER_SHARE)
                .unwrap()
        })
        .collect();
    assert_eq!(refused(connect("reader").await), Status::TOO_MANY_REQUESTS);
    drop(full);
    drop(socket);
    let (_socket, _) = connect("reader").await.expect("capacity returns");
}

#[tokio::test]
async fn quotas_refuse_writes_with_507_over_http() {
    let fixture = Fixture::new(&standard());
    let db = database();
    operations::apply_quotas(
        &db,
        &operations::QuotaConfig::parse(br#"{"default":100}"#).unwrap(),
    )
    .unwrap();
    let app = router(Arc::new(Server::new(fixture.grants(), db)));
    assert_eq!(append_op(&app, OP, &[1; 60], None).await.status, Status::OK);
    assert_eq!(
        append_op(&app, OTHER_OP, &[2; 60], None).await.status,
        Status::INSUFFICIENT_STORAGE
    );
    // Live rooms draw on the same budget.
    let live = |data: &str| {
        Request::put(format!("/v1/shares/{SHARE}/live/{}", "cd".repeat(32)))
            .header(AUTHORIZATION, "Bearer writer")
            .body(Body::from(
                json!({"expected": 0, "id": OP, "data": data}).to_string(),
            ))
            .unwrap()
    };
    use base64::Engine;
    let encoded = base64::engine::general_purpose::STANDARD.encode([3; 60]);
    assert_eq!(
        send(&app, live(&encoded)).await.status,
        Status::INSUFFICIENT_STORAGE
    );
    let encoded = base64::engine::general_purpose::STANDARD.encode([3; 30]);
    assert_eq!(send(&app, live(&encoded)).await.status, Status::OK);
}

#[test]
fn busy_databases_answer_503_during_authorization() {
    let path = std::env::temp_dir().join(format!("cairn-busy-{}.sqlite", std::process::id()));
    let _ = std::fs::remove_file(&path);
    let db = Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE ops (share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
           envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)) STRICT;",
    )
    .unwrap();
    initialize(&db).unwrap();
    // Another connection holds an exclusive lock, as a long administrator write would.
    let other = Connection::open(&path).unwrap();
    other.execute_batch("BEGIN EXCLUSIVE").unwrap();
    db.busy_timeout(std::time::Duration::from_millis(10))
        .unwrap();
    let grants: Vec<Grant> = serde_json::from_value(standard()).unwrap();
    let mut headers = HeaderMap::new();
    headers.insert(AUTHORIZATION, "Bearer stranger".parse().unwrap());
    let failure = Server::authorize(&db, &grants, &headers, SHARE, false).unwrap_err();
    assert_eq!(failure.status(), Status::SERVICE_UNAVAILABLE);
    headers.insert("x-cairn-scope", "folder".parse().unwrap());
    headers.insert(AUTHORIZATION, "Bearer owner".parse().unwrap());
    let failure = Server::authorize(&db, &grants, &headers, FOLDER, false).unwrap_err();
    assert_eq!(failure.status(), Status::SERVICE_UNAVAILABLE);
    other.execute_batch("ROLLBACK").unwrap();
    drop((db, other));
    let _ = std::fs::remove_file(&path);
}

#[tokio::test]
async fn downloads_record_the_cursor_per_page_not_per_envelope() {
    let fixture = Fixture::new(&standard());
    let server = Arc::new(Server::new(fixture.grants(), database()));
    let app = router(server.clone());
    let ids = ["a", "b", "c"].map(|c| c.repeat(32));
    for id in &ids {
        assert_eq!(append_op(&app, id, &[1; 40], None).await.status, Status::OK);
    }
    let next = |cursor: &str| {
        Request::get(format!("/v1/shares/{SHARE}/next/{cursor}"))
            .header(AUTHORIZATION, "Bearer reader")
            .body(Body::empty())
            .unwrap()
    };
    let cursor = || -> i64 {
        server
            .db
            .lock()
            .unwrap()
            .query_row(
                "SELECT cursor FROM access_v1 WHERE credential=?1",
                [hash("reader")],
                |r| r.get(0),
            )
            .unwrap()
    };
    assert_eq!(send(&app, next("start")).await.status, Status::OK);
    assert_eq!(send(&app, next(&ids[0])).await.status, Status::OK);
    assert_eq!(send(&app, next(&ids[1])).await.status, Status::OK);
    assert_eq!(cursor(), 0, "mid-download envelopes do not each write");
    assert_eq!(send(&app, next(&ids[2])).await.status, Status::NO_CONTENT);
    assert_eq!(cursor(), 3, "a caught-up client is recorded");
}

async fn batch(app: &Router, cursor: &str) -> Reply {
    send(
        app,
        Request::get(format!("/v1/shares/{SHARE}/next/{cursor}"))
            .header(AUTHORIZATION, "Bearer reader")
            .header("x-cairn-batch", "1")
            .body(Body::empty())
            .unwrap(),
    )
    .await
}

#[tokio::test]
async fn batches_stop_at_byte_limit_and_resume_at_last_id() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let data = vec![9; 1024 * 1024];
    for id in [OP, OTHER_OP] {
        assert_eq!(append_op(&app, id, &data, None).await.status, Status::OK);
    }
    for (cursor, id, sequence) in [("start", OP, 1_u64), (OP, OTHER_OP, 2)] {
        let page = batch(&app, cursor).await;
        assert_eq!(page.status, Status::OK);
        assert_eq!(page.headers["x-cairn-batch"], "1");
        assert_eq!(page.headers["x-cairn-role"], "viewer");
        assert_eq!(&page.body[..32], id.as_bytes());
        assert_eq!(&page.body[32..40], &sequence.to_be_bytes());
        assert_eq!(&page.body[40..44], &(data.len() as u32).to_be_bytes());
        assert_eq!(&page.body[44..], data);
    }
    assert_eq!(batch(&app, OTHER_OP).await.status, Status::NO_CONTENT);
    assert_eq!(batch(&app, SECOND).await.status, Status::CONFLICT);
}

#[tokio::test]
async fn small_records_page_by_count_in_log_order() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    for i in 1..=65 {
        assert_eq!(
            append_op(&app, &format!("{i:032x}"), &[i; 28], None)
                .await
                .status,
            Status::OK
        );
    }
    let first = batch(&app, "start").await;
    assert_eq!(first.body.len(), 64 * 72);
    for (i, frame) in first.body.as_chunks::<72>().0.iter().enumerate() {
        assert_eq!(&frame[44..], &[(i + 1) as u8; 28]);
    }
    let last = batch(&app, &format!("{:032x}", 64)).await;
    assert_eq!(&last.body[44..], &[65; 28]);
}

fn part_frame(id: &str, payload: &[u8]) -> Vec<u8> {
    [
        id.as_bytes(),
        &(payload.len() as u32).to_be_bytes(),
        payload,
    ]
    .concat()
}

fn put_parts(share: &str, token: &str) -> axum::http::request::Builder {
    Request::put(format!("/v1/shares/{share}/parts"))
        .header(AUTHORIZATION, format!("Bearer {token}"))
        .header("x-cairn-retention", "1")
}

#[tokio::test]
async fn part_uploads_replay_atomically_and_reject_conflicting_suffixes() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let first = part_frame(OP, &[1; 28]);
    let second = part_frame(OTHER_OP, &[2; 28]);
    let third = part_frame(SECOND, &[3; 28]);
    let pair = [first.clone(), second.clone()].concat();
    let upload = |data: Vec<u8>| put_parts(SHARE, "writer").body(Body::from(data)).unwrap();
    let empty = batch(&app, "start").await;
    assert_eq!(empty.headers["x-cairn-upload-batch"], "1");
    let denied = put_parts(SHARE, "reader")
        .body(Body::from(pair.clone()))
        .unwrap();
    assert_eq!(send(&app, denied).await.status, Status::FORBIDDEN);
    let stale = put_parts(SHARE, "writer")
        .header("x-cairn-after", SECOND)
        .body(Body::from(pair.clone()))
        .unwrap();
    assert_eq!(send(&app, stale).await.status, Status::CONFLICT);
    for invalid in [
        vec![],
        first.repeat(2),
        pair[..pair.len() - 1].to_vec(),
        part_frame(OP, &[0; 27]),
    ] {
        assert_eq!(
            send(&app, upload(invalid)).await.status,
            Status::BAD_REQUEST
        );
    }
    assert_eq!(batch(&app, "start").await.status, Status::NO_CONTENT);
    assert_eq!(send(&app, upload(pair.clone())).await.body, b"1");
    for conflict in [
        [third.clone(), first.clone()].concat(),
        [first.clone(), third.clone()].concat(),
        [second, first].concat(),
        part_frame(OP, &[9; 28]),
    ] {
        assert_eq!(send(&app, upload(conflict)).await.status, Status::CONFLICT);
    }
    assert_eq!(batch(&app, OTHER_OP).await.status, Status::NO_CONTENT);
    assert_eq!(send(&app, upload(third)).await.body, b"3");
    assert_eq!(send(&app, upload(pair)).await.body, b"1");
    assert_eq!(batch(&app, SECOND).await.status, Status::NO_CONTENT);
}

#[tokio::test]
async fn upload_bounds_and_epoch_apply_to_every_frame() {
    let fixture = Fixture::new(&standard());
    let app = fixture.router();
    let folder = |data: Vec<u8>| {
        put_parts(FOLDER, "owner")
            .header("x-cairn-scope", "folder")
            .header("x-cairn-epoch", "0")
            .body(Body::from(data))
            .unwrap()
    };
    let mixed = [part_frame(OP, &[0; 32]), part_frame(OTHER_OP, &[1; 32])].concat();
    assert_eq!(send(&app, folder(mixed)).await.status, Status::BAD_REQUEST);
    let frames: Vec<u8> = (0..65)
        .flat_map(|i| part_frame(&format!("{i:032x}"), &[0; 32]))
        .collect();
    assert_eq!(send(&app, folder(frames)).await.status, Status::BAD_REQUEST);
    assert_eq!(
        send(&app, folder(vec![0; UPLOAD_BYTES + 1])).await.status,
        Status::PAYLOAD_TOO_LARGE
    );
    let large = [
        part_frame(OP, &vec![0; 700_000]),
        part_frame(OTHER_OP, &vec![0; 700_000]),
    ]
    .concat();
    assert_eq!(send(&app, folder(large)).await.body, b"1");
}

#[tokio::test]
async fn temporary_ink_is_private_ordered_and_never_appended() {
    let fixture = Fixture::new(&standard());
    let db = Connection::open_in_memory().unwrap();
    initialize(&db).unwrap();
    let server = Arc::new(Server::new(fixture.grants(), db));
    let app = router(server.clone());
    let room = hash("ink");
    let path = format!("/v1/shares/{SHARE}/live/{room}/ink");
    let write = |token: &str, peer: &str, kind: &str, seq: u32, part: u32, parts: u32| {
        Request::put(format!(
            "{path}?kind={kind}&peer={peer}&seq={seq}&part={part}&parts={parts}"
        ))
        .header(AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::from("YWJj"))
        .unwrap()
    };
    let read = |after: u32| {
        Request::get(format!("{path}?peer={OP}&after={after}"))
            .header(AUTHORIZATION, "Bearer reader")
            .body(Body::empty())
            .unwrap()
    };
    assert_eq!(
        send(&app, write("reader", OP, "full", 1, 0, 1))
            .await
            .status,
        Status::FORBIDDEN
    );
    assert_eq!(
        send(&app, write("writer", OP, "full", 1, 0, 2))
            .await
            .status,
        Status::ACCEPTED
    );
    assert_eq!(send(&app, read(0)).await.json()["ops"], json!([]));
    assert_eq!(
        send(&app, write("writer", OP, "full", 1, 1, 2))
            .await
            .status,
        Status::NO_CONTENT
    );
    assert_eq!(
        send(&app, write("writer", OP, "delta", 3, 0, 1))
            .await
            .status,
        Status::CONFLICT
    );
    assert_eq!(
        send(&app, write("writer", OP, "delta", 2, 0, 1))
            .await
            .status,
        Status::NO_CONTENT
    );
    assert_eq!(
        send(&app, read(0)).await.json()["ops"],
        json!(["YWJjYWJj", "YWJj"])
    );
    assert_eq!(send(&app, read(1)).await.json()["ops"], json!(["YWJj"]));
    assert_eq!(
        send(&app, write("writer", OTHER_OP, "full", 1, 0, 1))
            .await
            .status,
        Status::NO_CONTENT
    );
    assert_eq!(send(&app, read(0)).await.json()["ops"], json!([]));
    assert_eq!(
        send(&app, write("writer", OTHER_OP, "end", 0, 0, 1))
            .await
            .status,
        Status::NO_CONTENT
    );
    assert_eq!(send(&app, read(0)).await.json()["head"], 2);
    fixture.write(&json!([{"share":SHARE,"token_hash":hash("reader"),"write":false}]));
    assert_eq!(
        send(&app, write("writer", OP, "ping", 0, 0, 1))
            .await
            .status,
        Status::FORBIDDEN
    );
    let count: i64 = server
        .db
        .lock()
        .unwrap()
        .query_row("SELECT count(*) FROM live_ops_v1", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 0);
}
