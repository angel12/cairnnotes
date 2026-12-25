//! Console sign-in, session and password-change behaviour.
use super::*;
use base64::Engine as _;
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicUsize, Ordering};

const ADMIN: &str = "ops@example.org";
const MEMBER: &str = "reader@example.org";
const PASS: &str = "correct horse";

struct Fixture {
    dir: PathBuf,
    console: Console,
    admin: String,
    member: String,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn fixture() -> Fixture {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let dir = std::env::temp_dir().join(format!(
        "cairn-web-test-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("db");
    let grants = dir.join("grants.json");
    std::fs::write(&grants, "[]").unwrap();
    let db = Connection::open(&path).unwrap();
    crate::initialize(&db).unwrap();
    let console = Console {
        db,
        path,
        grants,
        backups: dir.join("backups"),
        keep: Some(crate::backup::DEFAULT_KEEP),
        setup: None,
        sessions: HashMap::new(),
        limits: limits::Limiter::default(),
    };
    let mut ids = Vec::new();
    for (email, admin) in [(ADMIN, true), (MEMBER, false)] {
        let created = console
            .create(
                &json!({"name": email, "email": email, "password": PASS}),
                admin,
                false,
            )
            .unwrap();
        ids.push(created["id"].as_str().unwrap().to_owned());
    }
    let member = ids.pop().unwrap();
    let admin = ids.pop().unwrap();
    Fixture {
        dir,
        console,
        admin,
        member,
    }
}

fn login(c: &mut Console, body: Value, client: &str) -> Result<String, Status> {
    let mut token = String::new();
    c.execute("login", &body, &mut token, client)?;
    Ok(token)
}

fn sessions_of(c: &Console, user: &str) -> usize {
    c.sessions.values().filter(|s| s.user == user).count()
}

#[test]
fn known_and_unknown_emails_get_identical_login_responses() {
    let mut f = fixture();
    let cases = [
        (json!({}), Status::BAD_REQUEST),
        (json!({"password": " "}), Status::BAD_REQUEST),
        (json!({"password": "abc"}), Status::UNAUTHORIZED),
        (json!({"password": "wrong password"}), Status::UNAUTHORIZED),
    ];
    for (i, (fields, expected)) in cases.into_iter().enumerate() {
        for email in [MEMBER, "nobody@example.org"] {
            let mut body = fields.clone();
            body["email"] = json!(email);
            let client = format!("192.0.2.{i}");
            assert_eq!(
                login(&mut f.console, body, &client),
                Err(expected),
                "{email} {fields}"
            );
        }
    }
    // Native sign-in shares the same path.
    for email in [MEMBER, "nobody@example.org"] {
        let body = json!({"action": "signin", "email": email});
        assert_eq!(
            f.console.native(&HeaderMap::new(), &body, "198.51.100.1"),
            Err(Status::BAD_REQUEST)
        );
        let body = json!({"action": "signin", "email": email, "password": "abc"});
        assert_eq!(
            f.console.native(&HeaderMap::new(), &body, "198.51.100.2"),
            Err(Status::UNAUTHORIZED)
        );
    }
}

#[test]
fn one_client_failing_does_not_lock_out_others() {
    let mut f = fixture();
    let good = json!({"email": ADMIN, "password": PASS});
    login(&mut f.console, good.clone(), "203.0.113.5").unwrap();
    let bad = json!({"email": ADMIN, "password": "guess"});
    for _ in 0..limits::ADDRESS_FAILURES {
        assert_eq!(
            login(&mut f.console, bad.clone(), "198.51.100.66"),
            Err(Status::UNAUTHORIZED)
        );
    }
    let member = json!({"email": MEMBER, "password": PASS});
    // The guessing address is throttled, even for another account.
    assert_eq!(
        login(&mut f.console, member.clone(), "198.51.100.66"),
        Err(Status::TOO_MANY_REQUESTS)
    );
    // Everyone else signs in, including the attacked account from an address
    // that signed in to it before.
    login(&mut f.console, member, "198.51.100.67").unwrap();
    login(&mut f.console, good.clone(), "203.0.113.5").unwrap();
    // Native sign-in shares the budget.
    let native = json!({"action": "signin", "email": ADMIN, "password": PASS});
    assert_eq!(
        f.console
            .native(&HeaderMap::new(), &native, "198.51.100.66"),
        Err(Status::TOO_MANY_REQUESTS)
    );
    assert!(
        f.console
            .native(&HeaderMap::new(), &native, "203.0.113.5")
            .is_ok()
    );
}

#[test]
fn sessions_are_capped_per_account_and_overall() {
    let mut f = fixture();
    let body = json!({"email": MEMBER, "password": PASS});
    let first = login(&mut f.console, body.clone(), "192.0.2.1").unwrap();
    for _ in 1..SESSIONS_PER_ACCOUNT + 5 {
        login(&mut f.console, body.clone(), "192.0.2.1").unwrap();
    }
    assert_eq!(sessions_of(&f.console, &f.member), SESSIONS_PER_ACCOUNT);
    assert!(!f.console.sessions.contains_key(&first));
    // A full table still admits new sign-ins by evicting the oldest session.
    let far = admin::now() + TTL * 2;
    while f.console.sessions.len() < SESSIONS {
        let key = random().unwrap();
        f.console.sessions.insert(
            key,
            Session {
                user: format!("ghost{}", f.console.sessions.len()),
                revision: 1,
                expires: far,
            },
        );
    }
    let admin = json!({"email": ADMIN, "password": PASS});
    let token = login(&mut f.console, admin, "192.0.2.2").unwrap();
    assert!(f.console.sessions.contains_key(&token));
    assert_eq!(f.console.sessions.len(), SESSIONS);
}

#[test]
fn account_changes_drop_its_sessions() {
    let mut f = fixture();
    let admin = login(
        &mut f.console,
        json!({"email": ADMIN, "password": PASS}),
        "192.0.2.1",
    )
    .unwrap();
    for _ in 0..3 {
        login(
            &mut f.console,
            json!({"email": MEMBER, "password": PASS}),
            "192.0.2.2",
        )
        .unwrap();
    }
    let mut token = admin;
    let block = json!({"action": "block", "id": f.member, "blocked": true});
    f.console
        .execute("block", &block, &mut token, "192.0.2.1")
        .unwrap();
    assert_eq!(sessions_of(&f.console, &f.member), 0);
    assert_eq!(sessions_of(&f.console, &f.admin), 1);
}

#[test]
fn changing_your_own_password_needs_the_current_one() {
    let mut f = fixture();
    let mut token = login(
        &mut f.console,
        json!({"email": MEMBER, "password": PASS}),
        "192.0.2.1",
    )
    .unwrap();
    let id = f.member.clone();
    let mut change =
        |c: &mut Console, body: Value| c.execute("password", &body, &mut token, "192.0.2.1");
    let new = "new password";
    assert_eq!(
        change(&mut f.console, json!({"id": id, "password": new})),
        Err(Status::BAD_REQUEST)
    );
    assert_eq!(
        change(
            &mut f.console,
            json!({"id": id, "password": new, "current": "not it"})
        ),
        Err(Status::FORBIDDEN)
    );
    change(
        &mut f.console,
        json!({"id": id, "password": new, "current": PASS}),
    )
    .unwrap();
    login(
        &mut f.console,
        json!({"email": MEMBER, "password": new}),
        "192.0.2.1",
    )
    .unwrap();

    // An administrator resetting someone else's password needs no current one.
    let mut admin = login(
        &mut f.console,
        json!({"email": ADMIN, "password": PASS}),
        "192.0.2.3",
    )
    .unwrap();
    let reset = json!({"id": f.member, "password": "reset password"});
    f.console
        .execute("password", &reset, &mut admin, "192.0.2.3")
        .unwrap();
    // But an administrator changing their own does.
    let own = json!({"id": f.admin, "password": "another one"});
    assert_eq!(
        f.console.execute("password", &own, &mut admin, "192.0.2.3"),
        Err(Status::BAD_REQUEST)
    );
}

#[test]
fn wrong_current_passwords_are_throttled() {
    let mut f = fixture();
    let mut token = login(
        &mut f.console,
        json!({"email": MEMBER, "password": PASS}),
        "192.0.2.1",
    )
    .unwrap();
    let guess = json!({"id": f.member, "password": "new password", "current": "nope"});
    for _ in 0..limits::ADDRESS_FAILURES {
        assert_eq!(
            f.console
                .execute("password", &guess, &mut token, "192.0.2.1"),
            Err(Status::FORBIDDEN)
        );
    }
    assert_eq!(
        f.console
            .execute("password", &guess, &mut token, "192.0.2.1"),
        Err(Status::TOO_MANY_REQUESTS)
    );
}

#[test]
fn saving_envelopes_waits_for_another_writer() {
    let mut f = fixture();
    let (share, token) = ("a".repeat(32), "b".repeat(64));
    let hash = crate::backup::hex(&Sha256::digest(token.as_bytes()));
    std::fs::write(
        &f.console.grants,
        json!([{"share": share, "token_hash": hash, "write": true,
            "folder_only": true, "owner": true}])
        .to_string(),
    )
    .unwrap();
    f.console.db = crate::open_database(&f.console.path).unwrap();
    let browser = "d".repeat(64);
    f.console
        .db
        .execute(
            "INSERT INTO console_browsers VALUES(?,?,?)",
            params![browser, f.admin, "public"],
        )
        .unwrap();
    let other = crate::open_database(&f.console.path).unwrap();
    other
        .execute_batch("BEGIN IMMEDIATE; INSERT INTO console_names VALUES('c','other')")
        .unwrap();
    let writer = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(200));
        other.execute_batch("COMMIT").unwrap();
        other
    });
    let sealed = base64::engine::general_purpose::STANDARD.encode([7; 384]);
    let saved = f
        .console
        .protect(&json!({"share": share, "token": token, "boxes": {(browser.clone()): sealed}}));
    let other = writer.join().unwrap();
    assert_eq!(saved, Ok(json!({})));
    let stored: String = other
        .query_row(
            "SELECT sealed FROM console_envelopes WHERE share=? AND original=? AND browser=?",
            params![share, hash, browser],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(stored, sealed);
}

fn native(c: &mut Console, bearer: &str, body: Value, client: &str) -> Reply {
    let mut headers = HeaderMap::new();
    if !bearer.is_empty() {
        headers.insert("authorization", format!("Bearer {bearer}").parse().unwrap());
    }
    c.native(&headers, &body, client)
}

fn sign_in(c: &mut Console) -> Value {
    let body = json!({"action": "signin", "email": MEMBER, "password": PASS});
    native(c, "", body, "192.0.2.1").unwrap()
}

fn refresh(c: &mut Console, tokens: &Value) -> Reply {
    let body = json!({"action": "refresh", "refresh": tokens["refresh"]});
    native(c, "", body, "192.0.2.1")
}

fn denials(c: &Console) -> i64 {
    c.db.query_row("SELECT count(*) FROM audit_denials_v1", [], |r| r.get(0))
        .unwrap()
}

#[test]
fn unknown_tokens_are_throttled_without_writing() {
    let mut f = fixture();
    let c = &mut f.console;
    let tokens = sign_in(c);
    let flood = |c: &mut Console, n: usize, client: &str| -> Vec<Status> {
        (0..n)
            .map(|i| {
                let guess = random().unwrap();
                if i % 2 == 0 {
                    native(
                        c,
                        "",
                        json!({"action": "refresh", "refresh": guess}),
                        client,
                    )
                } else {
                    native(c, &guess, json!({"action": "me"}), client)
                }
                .unwrap_err()
            })
            .collect()
    };
    // Always 401: an app whose access token has expired refreshes only on 401.
    let refused = flood(c, 200, "192.0.2.1");
    assert!(refused.iter().all(|s| *s == Status::UNAUTHORIZED));
    let recorded = denials(c);
    assert!(recorded <= 30, "{recorded}");
    flood(c, 100, "192.0.2.1");
    assert_eq!(denials(c), recorded, "throttled requests write nothing");
    // Another address has its own budget. Valid tokens always work, even from
    // the flooding address, which may be a shared network.
    flood(c, 1, "192.0.2.2");
    assert_eq!(denials(c), recorded + 1);
    let access = tokens["access"].as_str().unwrap();
    native(c, access, json!({"action": "me"}), "192.0.2.1").unwrap();
    refresh(c, &tokens).unwrap();
    // Password sign-in keeps its separate budget.
    assert_eq!(sign_in(c)["user"]["email"], MEMBER);
}

#[test]
fn replaying_a_revoked_or_expired_session_is_throttled() {
    for ended in ["revoked=1,refresh=NULL", "refresh_expires=0"] {
        let mut f = fixture();
        let c = &mut f.console;
        let tokens = sign_in(c);
        let current = refresh(c, &tokens).unwrap();
        c.db.execute(&format!("UPDATE identity_sessions_v1 SET {ended}"), [])
            .unwrap();
        for _ in 0..100 {
            assert_eq!(refresh(c, &current), Err(Status::UNAUTHORIZED));
        }
        assert!(denials(c) <= 30, "{ended}");
    }
}

fn app(console: Console) -> App {
    App {
        origin: "http://127.0.0.1:1".into(),
        proxies: Arc::default(),
        console: Arc::new(Mutex::new(console)),
        waiting: Arc::new(tokio::sync::Semaphore::new(ACCOUNT_WAITERS)),
    }
}

#[tokio::test]
async fn console_requests_wait_briefly_for_account_requests() {
    let mut f = fixture();
    let db = Connection::open_in_memory().unwrap();
    let app = app(Console {
        db: std::mem::replace(&mut f.console.db, db),
        path: f.console.path.clone(),
        grants: f.console.grants.clone(),
        backups: f.console.backups.clone(),
        keep: None,
        setup: None,
        sessions: HashMap::new(),
        limits: limits::Limiter::default(),
    });
    let headers: HeaderMap = [
        ("origin", app.origin.as_str()),
        ("x-cairn-console", "1"),
        ("x-cairn-account", "1"),
    ]
    .into_iter()
    .map(|(k, v)| {
        (
            header::HeaderName::from_static(k),
            v.parse::<header::HeaderValue>().unwrap(),
        )
    })
    .collect();
    let held = app.console.clone().lock_owned().await;
    // A flood of account requests queues only so far.
    let queued: Vec<_> = (0..ACCOUNT_WAITERS)
        .map(|_| {
            tokio::spawn(account(
                State(app.clone()),
                headers.clone(),
                Extensions::new(),
                Json(json!({"action": "me"})),
            ))
        })
        .collect();
    while app.waiting.available_permits() > 0 {
        tokio::task::yield_now().await;
    }
    let refused = account(
        State(app.clone()),
        headers.clone(),
        Extensions::new(),
        Json(json!({"action": "me"})),
    )
    .await;
    assert_eq!(refused.unwrap_err(), Status::SERVICE_UNAVAILABLE);
    let console = tokio::spawn(api(
        State(app.clone()),
        headers,
        Extensions::new(),
        Json(json!({"action": "state"})),
    ));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    drop(held);
    assert_eq!(console.await.unwrap().unwrap().status(), Status::OK);
    for request in queued {
        let refused = request.await.unwrap().unwrap();
        assert_eq!(refused.status(), Status::UNAUTHORIZED);
    }
}

fn access(tokens: &Value) -> &str {
    tokens["access"].as_str().unwrap()
}

fn revoked(c: &Console) -> bool {
    c.db.query_row(
        "SELECT revoked IS NOT NULL FROM identity_sessions_v1",
        [],
        |r| r.get(0),
    )
    .unwrap()
}

#[test]
fn a_refresh_can_be_repeated_until_its_reply_is_used() {
    let mut f = fixture();
    let c = &mut f.console;
    let first = sign_in(c);
    // Two replies in a row never reach the device.
    let lost = refresh(c, &first).unwrap();
    refresh(c, &first).unwrap();
    let third = refresh(c, &first).unwrap();
    assert_eq!(third["session"], first["session"]);
    let me =
        |c: &mut Console, t: &Value| native(c, access(t), json!({"action": "me"}), "192.0.2.1");
    assert_eq!(me(c, &lost).unwrap_err(), Status::UNAUTHORIZED);
    me(c, &third).unwrap();
    assert!(!revoked(c));
    // The next rotation can lose its reply as well.
    refresh(c, &third).unwrap();
    refresh(c, &third).unwrap();
    assert!(!revoked(c));
}

#[test]
fn reusing_a_refresh_token_after_its_replacement_was_used_revokes_the_session() {
    type Use = fn(&mut Console, &Value);
    let by_access: Use = |c, t| {
        native(c, access(t), json!({"action": "me"}), "192.0.2.1").unwrap();
    };
    let by_refresh: Use = |c, t| {
        refresh(c, t).unwrap();
    };
    for used in [by_access, by_refresh] {
        let mut f = fixture();
        let c = &mut f.console;
        let first = sign_in(c);
        let second = refresh(c, &first).unwrap();
        used(c, &second);
        assert_eq!(refresh(c, &first), Err(Status::UNAUTHORIZED));
        assert!(revoked(c));
    }
}

#[test]
fn a_token_repeated_late_is_still_detected_once_spent() {
    let mut f = fixture();
    let c = &mut f.console;
    let first = sign_in(c);
    refresh(c, &first).unwrap();
    // The device was offline for a month before it tried again.
    c.db.execute("UPDATE identity_spent_v1 SET at=0", [])
        .unwrap();
    let second = refresh(c, &first).unwrap();
    refresh(c, &second).unwrap();
    assert_eq!(refresh(c, &first), Err(Status::UNAUTHORIZED));
    assert!(revoked(c));
}

#[test]
fn a_rotation_by_an_older_server_spends_the_token_before_it() {
    let mut f = fixture();
    let c = &mut f.console;
    let first = sign_in(c);
    refresh(c, &first).unwrap();
    // An older version rotates without knowing about unused replacements.
    c.db.execute_batch(
        "INSERT INTO identity_spent_v1 SELECT refresh,id,unixepoch() FROM identity_sessions_v1;
         UPDATE identity_sessions_v1 SET refresh='rotated'",
    )
    .unwrap();
    assert_eq!(refresh(c, &first), Err(Status::UNAUTHORIZED));
    assert!(revoked(c));
}

#[test]
fn two_holders_of_one_refresh_token_are_still_detected() {
    let mut f = fixture();
    let c = &mut f.console;
    let first = sign_in(c);
    // A thief repeats the owner's refresh before the owner uses the reply.
    let owner = refresh(c, &first).unwrap();
    refresh(c, &first).unwrap();
    assert_eq!(refresh(c, &owner), Err(Status::UNAUTHORIZED));
    assert!(revoked(c));
}

#[test]
fn repeating_a_refresh_after_a_password_change_only_signs_out() {
    let mut f = fixture();
    let c = &mut f.console;
    let first = sign_in(c);
    refresh(c, &first).unwrap();
    identity::expire_user(&c.db, &f.member).unwrap();
    assert_eq!(refresh(c, &first), Err(Status::UNAUTHORIZED));
    assert!(!revoked(c), "linked devices keep syncing");
}
