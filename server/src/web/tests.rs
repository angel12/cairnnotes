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
    let mut console = Console {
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
    console.sessions.clear();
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
    let mut body = body;
    body["action"] = json!("login");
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
    let other = crate::open_database(&f.console.path).unwrap();
    other
        .execute_batch("BEGIN IMMEDIATE; INSERT INTO console_names VALUES('c','other')")
        .unwrap();
    let writer = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(200));
        other.execute_batch("COMMIT").unwrap();
    });
    let sealed = base64::engine::general_purpose::STANDARD.encode([7; 384]);
    let saved = f
        .console
        .protect(&json!({"share": share, "token": token, "boxes": {"d".repeat(64): sealed}}));
    writer.join().unwrap();
    assert_eq!(saved, Ok(json!({})));
}
