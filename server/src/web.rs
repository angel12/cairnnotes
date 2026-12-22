//! Opt-in, same-origin web console. Sessions are process-local. Web passwords
//! never authorize the sync protocol and owner key material stays in the browser.
mod identity;
mod limits;
mod ownership;
use crate::{Status, access, admin, backup, retention, stats, valid_hex, valid_id};
use argon2::{Argon2, PasswordHash, PasswordHasher, PasswordVerifier, password_hash::SaltString};
use axum::{
    Json, Router,
    extract::{ConnectInfo, DefaultBodyLimit, Extension, State},
    http::{Extensions, HeaderMap, header},
    response::{IntoResponse, Response},
    routing::{get, post},
};
pub(crate) use ownership::effective;
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    net::SocketAddr,
    path::PathBuf,
    sync::{Arc, OnceLock},
};
use subtle::ConstantTimeEq;
use tokio::sync::Mutex;

pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    ownership::initialize(db)?;
    identity::initialize(db)?;
    db.execute_batch("CREATE TABLE IF NOT EXISTS console_users(
        id TEXT PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE NOT NULL COLLATE NOCASE,
        password TEXT NOT NULL, admin INTEGER NOT NULL, blocked INTEGER NOT NULL DEFAULT 0,
        created INTEGER NOT NULL, revision INTEGER NOT NULL DEFAULT 1) STRICT;
        CREATE TABLE IF NOT EXISTS console_devices(
        share TEXT NOT NULL, hash TEXT NOT NULL, user TEXT NOT NULL, PRIMARY KEY(share,hash)) STRICT;
        CREATE TABLE IF NOT EXISTS console_names(share TEXT PRIMARY KEY,name TEXT NOT NULL) STRICT;")
}

// A removed account leaves its device mappings denied until an administrator
// explicitly reassigns them. Existing unmapped grants keep working.
pub fn check_device(db: &Connection, share: &str, hash: &str) -> Result<(), Status> {
    let denied:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM console_devices d
        LEFT JOIN console_users u ON u.id=d.user WHERE d.share=? AND d.hash=? AND coalesce(u.blocked,1)=1)",
        params![share,hash],|r|r.get(0)).map_err(crate::operations::sqlite_status)?;
    // A credential linked to a revoked native session stops at once.
    let denied = denied
        || identity::revoked_link(db, share, hash).map_err(crate::operations::sqlite_status)?;
    if denied {
        Err(Status::FORBIDDEN)
    } else {
        Ok(())
    }
}

struct Session {
    user: String,
    revision: i64,
    expires: i64,
}
struct Console {
    db: Connection,
    path: PathBuf,
    grants: PathBuf,
    backups: PathBuf,
    /// Newest backups kept when the console prunes; `None` never prunes.
    keep: Option<usize>,
    setup: Option<String>,
    sessions: HashMap<String, Session>,
    limits: limits::Limiter,
}
#[derive(Clone)]
struct App {
    origin: String,
    proxies: Arc<limits::Proxies>,
    console: Arc<Mutex<Console>>,
    /// Bounds the account requests queued for `console`.
    waiting: Arc<tokio::sync::Semaphore>,
}
/// Account requests waiting for the console at once. More are answered 503.
const ACCOUNT_WAITERS: usize = 64;
/// How long a console request waits for the one before it. A long one, such as a
/// backup, still answers 503.
const CONSOLE_WAIT: std::time::Duration = std::time::Duration::from_secs(2);
type Reply = Result<Value, Status>;
const COOKIE: &str = "cairn_console";
const TTL: i64 = 8 * 3600;
/// Web sessions kept per account. Signing in again evicts the oldest.
const SESSIONS_PER_ACCOUNT: usize = 10;
/// Web sessions kept in memory. When full, the oldest session is evicted.
const SESSIONS: usize = 4096;

fn asset(content_type: &'static str, body: &'static str) -> Response {
    const POLICY: &str = "default-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'";
    (
        [
            (header::CONTENT_TYPE, content_type),
            (header::CACHE_CONTROL, "no-store"),
            (header::CONTENT_SECURITY_POLICY, POLICY),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            (header::REFERRER_POLICY, "no-referrer"),
        ],
        body,
    )
        .into_response()
}

pub fn routes(path: PathBuf, grants: PathBuf) -> Result<Router, Box<dyn std::error::Error>> {
    let Ok(origin) = std::env::var("CAIRN_WEB_ORIGIN") else {
        return Ok(Router::new());
    };
    if origin.is_empty() {
        return Ok(Router::new());
    }
    let uri: axum::http::Uri = origin.parse()?;
    let authority = uri.authority().ok_or("Missing web origin host")?;
    if origin != format!("{}://{}", uri.scheme_str().unwrap_or_default(), authority)
        || authority.as_str().contains('@')
        || !(uri.scheme_str() == Some("https")
            || (uri.scheme_str() == Some("http") && uri.host() == Some("127.0.0.1")))
    {
        return Err("CAIRN_WEB_ORIGIN must be an exact HTTPS origin or HTTP on 127.0.0.1, without a trailing slash".into());
    }
    let setup = std::env::var("CAIRN_WEB_BOOTSTRAP")
        .ok()
        .filter(|v| !v.is_empty());
    let db = admin::open(&path)?;
    if !has_users(&db)? && !setup.as_ref().is_some_and(|k| valid_hex(k, 64)) {
        return Err(
            "First use requires CAIRN_WEB_BOOTSTRAP (64 random lowercase hex characters)".into(),
        );
    }
    // Pay for the unknown-email hash now, not on the first such sign-in.
    dummy().map_err(|_| "Could not prepare the sign-in hash")?;
    let proxies = limits::Proxies::parse(std::env::var("CAIRN_TRUSTED_PROXIES").ok().as_deref())?;
    let backups = std::env::var_os("CAIRN_WEB_BACKUPS")
        .map(PathBuf::from)
        .unwrap_or_else(|| path.with_extension("backups"));
    let keep = match std::env::var("CAIRN_WEB_BACKUP_KEEP") {
        // Compose passes an unset variable through as an empty string.
        Err(std::env::VarError::NotPresent) => Some(backup::DEFAULT_KEEP),
        Ok(value) if value.is_empty() => Some(backup::DEFAULT_KEEP),
        Ok(value) => match value.parse::<usize>() {
            Ok(0) => None,
            Ok(n) => Some(n),
            Err(_) => {
                return Err("CAIRN_WEB_BACKUP_KEEP must be a whole number (0 never prunes)".into());
            }
        },
        Err(err) => return Err(err.into()),
    };
    let app = App {
        origin,
        proxies: Arc::new(proxies),
        console: Arc::new(Mutex::new(Console {
            db,
            path,
            grants,
            backups,
            keep,
            setup,
            sessions: HashMap::new(),
            limits: limits::Limiter::default(),
        })),
        waiting: Arc::new(tokio::sync::Semaphore::new(ACCOUNT_WAITERS)),
    };
    Ok(Router::new()
        .route(
            "/app",
            get(|| async { axum::response::Redirect::temporary("/app/") }),
        )
        .route(
            "/app/",
            get(|| async {
                asset(
                    "text/html; charset=utf-8",
                    include_str!("../web/index.html"),
                )
            }),
        )
        .route(
            "/app/app.css",
            get(|| async { asset("text/css", include_str!("../web/app.css")) }),
        )
        .route(
            "/app/app.js",
            get(|| async { asset("text/javascript", include_str!("../web/app.js")) }),
        )
        .route(
            "/app/qrcode.js",
            get(|| async { asset("text/javascript", include_str!("../web/qrcode.js")) }),
        )
        .route("/app/api", post(api))
        .route("/v1/account", post(account))
        .layer(DefaultBodyLimit::max(32 * 1024))
        .with_state(app))
}

fn internal(e: impl std::fmt::Display) -> Status {
    eprintln!("Console operation failed: {e}");
    Status::INTERNAL_SERVER_ERROR
}
fn has_users(db: &Connection) -> rusqlite::Result<bool> {
    db.query_row("SELECT EXISTS(SELECT 1 FROM console_users)", [], |r| {
        r.get(0)
    })
}
fn random() -> Result<String, Status> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes).map_err(internal)?;
    Ok(backup::hex(&bytes))
}
fn required<'a>(v: &'a Value, key: &str) -> Result<&'a str, Status> {
    v[key]
        .as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
        .ok_or(Status::BAD_REQUEST)
}
fn flag(v: &Value, key: &str) -> Result<bool, Status> {
    v[key].as_bool().ok_or(Status::BAD_REQUEST)
}
fn password(v: &Value) -> Result<String, Status> {
    let pass = required(v, "password")?;
    if pass.chars().count() < 5 {
        return Err(Status::BAD_REQUEST);
    }
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(internal)?;
    let salt = SaltString::encode_b64(&bytes).map_err(internal)?;
    Ok(Argon2::default()
        .hash_password(pass.as_bytes(), &salt)
        .map_err(internal)?
        .to_string())
}
/// Unknown emails verify against this hash so they cost the same as known ones.
fn dummy() -> Result<&'static str, Status> {
    static DUMMY: OnceLock<String> = OnceLock::new();
    if let Some(hash) = DUMMY.get() {
        return Ok(hash);
    }
    let hash = password(&json!({"password": random()?}))?;
    Ok(DUMMY.get_or_init(|| hash))
}
fn verify(pass: &str, hash: &str) -> Result<bool, Status> {
    let hash = PasswordHash::new(hash).map_err(internal)?;
    Ok(Argon2::default()
        .verify_password(pass.as_bytes(), &hash)
        .is_ok())
}
fn peer(extensions: &Extensions) -> Option<std::net::IpAddr> {
    extensions
        .get::<ConnectInfo<SocketAddr>>()
        .map(|c| c.0.ip())
}
fn identity(v: &Value) -> Result<(&str, String), Status> {
    let email = required(v, "email")?.trim().to_ascii_lowercase();
    if !email
        .split_once('@')
        .is_some_and(|(l, r)| !l.is_empty() && !r.is_empty() && !r.contains('@'))
        || email.contains(char::is_whitespace)
    {
        return Err(Status::BAD_REQUEST);
    }
    Ok((required(v, "name")?.trim(), email))
}
fn cookie(headers: &HeaderMap) -> String {
    headers
        .get(header::COOKIE)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| {
            s.split(';')
                .find_map(|p| p.trim().strip_prefix("cairn_console="))
        })
        .unwrap_or_default()
        .to_owned()
}
async fn api(
    State(app): State<App>,
    headers: HeaderMap,
    extensions: Extensions,
    Json(body): Json<Value>,
) -> Result<Response, Status> {
    if headers.get(header::ORIGIN).and_then(|h| h.to_str().ok()) != Some(&app.origin)
        || headers.get("x-cairn-console").is_none_or(|v| v != "1")
    {
        return Err(Status::FORBIDDEN);
    }
    let secure = if app.origin.starts_with("https:") {
        "; Secure"
    } else {
        ""
    };
    let mut token = cookie(&headers);
    let client = app.proxies.client(&headers, peer(&extensions));
    let action = required(&body, "action")?.to_owned();
    let set_cookie = matches!(action.as_str(), "login" | "setup" | "logout");
    let mut console = tokio::time::timeout(CONSOLE_WAIT, app.console.lock_owned())
        .await
        .map_err(|_| Status::SERVICE_UNAVAILABLE)?;
    let (data, token) = tokio::task::spawn_blocking(move || {
        let before = console.sessions.get(&token).map(|s| s.user.clone());
        let result = console.execute(&action, &body, &mut token, &client);
        // Never record client-controlled command names, credentials or labels.
        if matches!(
            action.as_str(),
            "setup"
                | "login"
                | "logout"
                | "create"
                | "edit"
                | "block"
                | "delete"
                | "password"
                | "link"
                | "newShare"
                | "rename"
                | "revokePairing"
                | "revoke"
                | "backup"
                | "verify"
                | "apply"
                | "recoverOwner"
        ) {
            let actor = console
                .sessions
                .get(&token)
                .map(|s| s.user.clone())
                .or(before);
            let share = body["share"].as_str().filter(|s| valid_id(s));
            let status = result.as_ref().err().map_or(200, |e| e.as_u16());
            identity::audit(
                &console.db,
                &format!("console.{action}"),
                actor.as_deref(),
                share,
                status,
            );
        }
        let data = result?;
        Ok::<_, Status>((data, token))
    })
    .await
    .map_err(internal)??;
    let mut response = Json(data).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, "no-store".parse().map_err(internal)?);
    if set_cookie {
        let age = if token.is_empty() { 0 } else { TTL };
        let value = format!(
            "{COOKIE}={token}; HttpOnly; SameSite=Strict; Path=/app/api; Max-Age={age}{secure}"
        );
        response
            .headers_mut()
            .insert(header::SET_COOKIE, value.parse().map_err(internal)?);
    }
    Ok(response)
}

/// Native account API. Browsers are excluded: a foreign Origin is refused and
/// the custom header plus JSON body force a CORS preflight this server never
/// answers. Request bodies and tokens are never logged.
async fn account(
    State(app): State<App>,
    headers: HeaderMap,
    extensions: Extensions,
    Json(body): Json<Value>,
) -> Result<Response, Status> {
    if headers
        .get(header::ORIGIN)
        .is_some_and(|o| o.to_str().ok() != Some(app.origin.as_str()))
        || headers.get("x-cairn-account").is_none_or(|v| v != "1")
    {
        return Err(Status::FORBIDDEN);
    }
    let client = app.proxies.client(&headers, peer(&extensions));
    let _waiting = app
        .waiting
        .try_acquire()
        .map_err(|_| Status::SERVICE_UNAVAILABLE)?;
    let mut console = app.console.clone().lock_owned().await;
    let reply = tokio::task::spawn_blocking(move || console.native(&headers, &body, &client))
        .await
        .map_err(internal)?;
    if reply == Err(Status::UNAUTHORIZED) {
        // The console audits these within a budget. A second row for each from
        // the request middleware would let a flood keep the database writing.
        return Ok((Status::UNAUTHORIZED, Extension(crate::operations::Audited)).into_response());
    }
    let data = reply?;
    let mut response = Json(data).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, "no-store".parse().map_err(internal)?);
    Ok(response)
}

impl Console {
    fn execute(&mut self, action: &str, v: &Value, token: &mut String, client: &str) -> Reply {
        let now = admin::now();
        self.sessions.retain(|_, s| s.expires > now);
        if action == "logout" {
            self.sessions.remove(token);
            token.clear();
            return Ok(json!({}));
        }
        if matches!(action, "setup" | "login") {
            let account = v["email"].as_str().map(limits::account_key);
            if !self.limits.allows(now, client, account.as_deref()) {
                return Err(Status::TOO_MANY_REQUESTS);
            }
            if action == "setup" {
                if has_users(&self.db).map_err(internal)?
                    || !self.setup.as_ref().is_some_and(|k| {
                        bool::from(
                            k.as_bytes()
                                .ct_eq(v["key"].as_str().unwrap_or_default().as_bytes()),
                        )
                    })
                {
                    self.limits.fail(now, client, None);
                    return Err(Status::FORBIDDEN);
                }
                self.create(v, true, true)?;
                self.setup = None;
            }
            let (id, revision) = self
                .authenticate(v, client)?
                .map_err(|_| Status::UNAUTHORIZED)?;
            self.start(id, revision, token)?;
        }
        let Some(session) = self.sessions.get(token) else {
            if action == "state" {
                return Ok(json!({"setup":!has_users(&self.db).map_err(internal)?}));
            }
            return Err(Status::UNAUTHORIZED);
        };
        let id = session.user.clone();
        let me = self
            .db
            .query_row(
                "SELECT id,name,email,admin,blocked,created FROM console_users
             WHERE id=? AND revision=? AND blocked=0",
                params![id, session.revision],
                user,
            )
            .optional()
            .map_err(internal)?;
        let Some(me) = me else {
            self.sessions.remove(token);
            if action == "state" {
                return Ok(json!({"setup":false}));
            }
            return Err(Status::UNAUTHORIZED);
        };
        let admin = me["admin"] == true;
        let email = me["email"].as_str().unwrap_or_default().to_owned();
        match action {
            "state" | "login" | "setup" => self.dashboard(me),
            "protect" => self.protect(v),
            "link" => self.link(v, &id, admin),
            "sessions" => Ok(json!({"sessions":identity::sessions(
                &self.db,
                if admin { None } else { Some(&id) },
                None,
            )?})),
            "revokeSession" => {
                let session = required(v, "session")?;
                let owner = self
                    .db
                    .query_row(
                        "SELECT user FROM identity_sessions_v1 WHERE id=?",
                        [session],
                        |r| r.get::<_, String>(0),
                    )
                    .optional()
                    .map_err(internal)?
                    .ok_or(Status::NOT_FOUND)?;
                if owner != id && !admin {
                    return Err(Status::FORBIDDEN);
                }
                let result = identity::revoke(&self.db, "id", session)?;
                identity::audit(&self.db, "console.revokeSession", Some(&id), None, 200);
                Ok(result)
            }
            "password" if required(v, "id")? == id => {
                // A borrowed session must not be enough to take the account.
                let account = limits::account_key(&email);
                if !self.limits.allows(now, client, Some(&account)) {
                    return Err(Status::TOO_MANY_REQUESTS);
                }
                let current = required(v, "current")?;
                let hash: String = self
                    .db
                    .query_row(
                        "SELECT password FROM console_users WHERE id=?",
                        [&id],
                        |r| r.get(0),
                    )
                    .map_err(internal)?;
                if !verify(current, &hash)? {
                    self.limits.fail(now, client, Some(&account));
                    return Err(Status::FORBIDDEN);
                }
                self.modify(action, v, &id)
            }
            _ if !admin => Err(Status::FORBIDDEN),
            // Only a current administrator may complete an inherited transfer.
            "recoverOwner" => self.recover_owner(v, &id),
            "transferPreview" => self.transfer_preview(v, &id),
            "enroll" => self.enroll(v, &id),
            "create" => self.create(v, flag(v, "admin")?, false),
            "edit" | "block" | "delete" | "password" => self.modify(action, v, &id),
            "newShare" => {
                let share = required(v, "share")?;
                let hash = required(v, "hash")?;
                if !valid_id(share) || !valid_hex(hash, 64) {
                    return Err(Status::BAD_REQUEST);
                }
                let name = required(v, "name")?;
                let exists = self
                    .db
                    .query_row(
                        "SELECT EXISTS(SELECT 1 FROM ops WHERE share=?1
                      UNION ALL SELECT 1 FROM groups_v1 WHERE share=?1
                      UNION ALL SELECT 1 FROM live_ops_v1 WHERE share=?1)",
                        [share],
                        |r| r.get::<_, bool>(0),
                    )
                    .map_err(internal)?;
                if exists {
                    return Err(Status::CONFLICT);
                }
                access::add_owner(&self.grants, share, hash).map_err(internal)?;
                self.db
                    .execute(
                        "INSERT OR REPLACE INTO console_names VALUES(?,?)",
                        params![share, name],
                    )
                    .map_err(internal)?;
                self.assign(share, hash, &id)
            }
            "rename" => {
                let share = required(v, "share")?;
                if !valid_id(share) {
                    return Err(Status::BAD_REQUEST);
                }
                self.db
                    .execute(
                        "INSERT OR REPLACE INTO console_names VALUES(?,?)",
                        params![share, required(v, "name")?],
                    )
                    .map_err(internal)?;
                Ok(json!({}))
            }
            "revokePairing" => {
                if !crate::pairing::remove(&self.db, required(v, "share")?, required(v, "hash")?)
                    .map_err(internal)?
                {
                    return Err(Status::NOT_FOUND);
                }
                Ok(json!({}))
            }
            "revoke" => {
                let hash = required(v, "hash")?;
                if !valid_hex(hash, 64) {
                    return Err(Status::BAD_REQUEST);
                }
                access::revoke(
                    &self.grants,
                    Some(&self.db),
                    required(v, "share")?,
                    hash,
                    access::OwnerLockout::Refuse,
                    admin::Mode::Apply,
                )
                .map_err(internal)?;
                Ok(json!({}))
            }
            "backup" => {
                let path = backup::create(&self.path, Some(&self.grants), &self.backups)
                    .map_err(internal)?;
                // A failed prune never fails the backup that was just verified.
                let pruned = self.keep.map_or(0, |keep| {
                    backup::prune(&self.backups, keep, admin::Mode::Apply).map_or_else(
                        |err| {
                            eprintln!("pruning backups: {err:#}");
                            0
                        },
                        |pruned| pruned.removed.len(),
                    )
                });
                Ok(json!({"name":path.file_name().and_then(|s|s.to_str()),"pruned":pruned}))
            }
            "verify" => {
                let name = required(v, "file")?;
                if !self.files()?.iter().any(|f| f["name"] == name) {
                    return Err(Status::BAD_REQUEST);
                }
                let manifest = backup::verify(&self.backups.join(name)).map_err(internal)?;
                Ok(json!({"shares":manifest.summary.shares.len()}))
            }
            "plan" | "apply" => {
                let policy: retention::Policy =
                    serde_json::from_value(v["policy"].clone()).map_err(|_| Status::BAD_REQUEST)?;
                policy.validate().map_err(|_| Status::BAD_REQUEST)?;
                if action == "plan" {
                    return serde_json::to_value(
                        retention::plan(&self.db, &self.grants, &policy, now).map_err(internal)?,
                    )
                    .map_err(internal);
                }
                retention::apply(
                    &mut self.db,
                    &self.path,
                    &self.grants,
                    &policy,
                    required(v, "digest")?,
                    &self.backups,
                )
                .map_err(|e| {
                    eprintln!("{e}");
                    Status::CONFLICT
                })?;
                Ok(json!({}))
            }
            _ => Err(Status::BAD_REQUEST),
        }
    }
    /// Checks an email and password for console login and native sign-in.
    /// Known and unknown emails take the same path: the request shape is
    /// validated first, and exactly one Argon2 verification runs either way.
    /// A refusal carries the account ID, when there is one, for auditing.
    fn authenticate(
        &mut self,
        v: &Value,
        client: &str,
    ) -> Result<Result<(String, i64), Option<String>>, Status> {
        let now = admin::now();
        let email = required(v, "email")?.trim();
        let pass = required(v, "password")?;
        let account = limits::account_key(email);
        let row = self
            .db
            .query_row(
                "SELECT id,password,revision,blocked FROM console_users WHERE email=?",
                [email],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, bool>(3)?,
                    ))
                },
            )
            .optional()
            .map_err(internal)?;
        let Some((id, hash, revision, blocked)) = row else {
            verify(pass, dummy()?)?;
            self.limits.fail(now, client, Some(&account));
            return Ok(Err(None));
        };
        if !verify(pass, &hash)? || blocked {
            self.limits.fail(now, client, Some(&account));
            return Ok(Err(Some(id)));
        }
        self.limits.succeed(now, client, &account);
        Ok(Ok((id, revision)))
    }
    /// Issues a web session, keeping each account's newest sessions only.
    fn start(&mut self, user: String, revision: i64, token: &mut String) -> Result<(), Status> {
        self.sessions.remove(token);
        let mut mine: Vec<(i64, String)> = self
            .sessions
            .iter()
            .filter(|(_, s)| s.user == user)
            .map(|(k, s)| (s.expires, k.clone()))
            .collect();
        mine.sort_unstable();
        let excess = (mine.len() + 1).saturating_sub(SESSIONS_PER_ACCOUNT);
        for (_, old) in mine.into_iter().take(excess) {
            self.sessions.remove(&old);
        }
        if self.sessions.len() >= SESSIONS {
            let oldest = self
                .sessions
                .iter()
                .min_by_key(|(_, s)| s.expires)
                .map(|(k, _)| k.clone());
            if let Some(oldest) = oldest {
                self.sessions.remove(&oldest);
            }
        }
        *token = random()?;
        self.sessions.insert(
            token.clone(),
            Session {
                user,
                revision,
                expires: admin::now() + TTL,
            },
        );
        Ok(())
    }
    fn create(&self, v: &Value, admin: bool, setup: bool) -> Reply {
        let (name, email) = identity(v)?;
        let id = random()?;
        let n = self
            .db
            .execute(
                "INSERT INTO console_users(id,name,email,password,admin,created)
            SELECT ?,?,?,?,?,? WHERE ?=0 OR NOT EXISTS(SELECT 1 FROM console_users)
            ON CONFLICT(email) DO NOTHING",
                params![id, name, email, password(v)?, admin, admin::now(), setup],
            )
            .map_err(internal)?;
        if n == 0 {
            return Err(Status::CONFLICT);
        }
        Ok(json!({"id":id}))
    }
    fn modify(&mut self, action: &str, v: &Value, actor: &str) -> Reply {
        let id = required(v, "id")?;
        if id == actor && !matches!(action, "password" | "edit") {
            return Err(Status::FORBIDDEN);
        }
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(internal)?;
        let mut moved = Vec::new();
        if action == "delete" {
            moved = ownership::transfer(&tx, &self.grants, id, actor)?;
        }
        if action == "delete" || (action == "edit" && !flag(v, "admin")?) {
            ownership::forget(&tx, id)?;
        }
        // Native sessions follow the account revision like web sessions. Only
        // deletion revokes them, which also records why linked devices stop.
        if action == "delete" {
            identity::end_user(&tx, id)?;
        } else {
            identity::expire_user(&tx, id)?;
        }
        let n = match action {
            "edit" => {
                let (name, email) = identity(v)?;
                let admin = flag(v, "admin")?;
                if id == actor && !admin {
                    return Err(Status::FORBIDDEN);
                }
                tx.execute(
                    "UPDATE OR IGNORE console_users SET name=?,email=?,admin=?,
                     revision=revision+1 WHERE id=?",
                    params![name, email, admin, id],
                )
            }
            "password" => tx.execute(
                "UPDATE console_users SET password=?,revision=revision+1
                 WHERE id=?",
                params![password(v)?, id],
            ),
            "block" => tx.execute(
                "UPDATE console_users SET blocked=?,revision=revision+1
                 WHERE id=?",
                params![flag(v, "blocked")?, id],
            ),
            "delete" => tx.execute("DELETE FROM console_users WHERE id=?", [id]),
            _ => return Err(Status::BAD_REQUEST),
        }
        .map_err(internal)?;
        if n == 0
            || !tx
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM console_users WHERE admin=1 AND blocked=0)",
                    [],
                    |r| r.get::<_, bool>(0),
                )
                .map_err(internal)?
        {
            return Err(Status::CONFLICT);
        }
        // An address that knew the old password no longer vouches for itself.
        let stale = (action == "password")
            .then(|| {
                tx.query_row("SELECT email FROM console_users WHERE id=?", [id], |r| {
                    r.get::<_, String>(0)
                })
            })
            .transpose()
            .map_err(internal)?;
        tx.commit().map_err(internal)?;
        if let Some(email) = stale {
            self.limits.forget(&limits::account_key(&email));
        }
        // The revision changed, so the account's web sessions are dead. Drop
        // them now rather than leaving them in the table until they expire.
        self.sessions.retain(|_, s| s.user != id);
        Ok(json!({"transferred":moved}))
    }
    fn assign(&self, share: &str, hash: &str, id: &str) -> Reply {
        let n = self
            .db
            .execute(
                "INSERT OR REPLACE INTO console_devices
             SELECT ?,?,id FROM console_users WHERE id=? AND blocked=0",
                params![share, hash, id],
            )
            .map_err(internal)?;
        if n == 0 {
            return Err(Status::CONFLICT);
        }
        // An administrator's explicit reassignment clears a native revocation.
        self.db
            .execute(
                "DELETE FROM identity_links_v1 WHERE share=? AND hash=?",
                params![share, hash],
            )
            .map_err(internal)?;
        Ok(json!({}))
    }
    fn link(&self, v: &Value, actor: &str, admin: bool) -> Reply {
        use sha2::{Digest, Sha256};
        let share = required(v, "share")?;
        if !valid_id(share) {
            return Err(Status::BAD_REQUEST);
        }
        let proof = v.get("token").is_some();
        let hash = if proof {
            crate::backup::hex(&Sha256::digest(required(v, "token")?.as_bytes()))
        } else if admin {
            required(v, "hash")?.to_owned()
        } else {
            return Err(Status::FORBIDDEN);
        };
        if !access::collect(&self.db, &self.grants, Some(share))
            .map_err(internal)?
            .iter()
            .any(|d| d.hash.as_ref() == Some(&hash))
        {
            return Err(Status::FORBIDDEN);
        }
        if !proof {
            if self.db.query_row("SELECT EXISTS(SELECT 1 FROM console_owners WHERE share=? AND hash=? AND pending=1)",
                params![share,hash],|r|r.get::<_,bool>(0)).map_err(internal)?{return Err(Status::CONFLICT)}
            return self.assign(share, &hash, required(v, "user")?);
        }
        let n = self
            .db
            .execute(
                "INSERT INTO console_devices VALUES(?,?,?)
             ON CONFLICT(share,hash) DO UPDATE SET user=excluded.user WHERE user=excluded.user",
                params![share, hash, actor],
            )
            .map_err(internal)?;
        if n == 0 {
            return Err(Status::CONFLICT);
        }
        Ok(json!({}))
    }
    fn files(&self) -> Result<Vec<Value>, Status> {
        let mut files = Vec::new();
        if self.backups.try_exists().map_err(internal)? {
            for entry in std::fs::read_dir(&self.backups).map_err(internal)? {
                let entry = entry.map_err(internal)?;
                let name = entry.file_name().to_string_lossy().to_string();
                if name.starts_with("cairn-")
                    && name.ends_with(".sqlite")
                    && entry.file_type().map_err(internal)?.is_file()
                {
                    let meta = entry.metadata().map_err(internal)?;
                    let at = meta
                        .modified()
                        .map_err(internal)?
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_secs();
                    files.push(json!({"name":name,"bytes":meta.len(),"at":at}));
                }
            }
        }
        files.sort_by_key(|v| std::cmp::Reverse(v["at"].as_u64()));
        Ok(files)
    }
    fn dashboard(&self, me: Value) -> Reply {
        let admin = me["admin"] == true;
        let report = stats::collect(&self.db, &self.path, &self.grants).map_err(internal)?;
        let mut devices = Vec::new();
        let mut lookup = self
            .db
            .prepare("SELECT user FROM console_devices WHERE share=? AND hash=?")
            .map_err(internal)?;
        // Only linked members see a folder roster. Never expose another
        // device's label, hash, email, account ID or pending invitations.
        let mut rosters: HashMap<String, Vec<Value>> = HashMap::new();
        let mut names = self
            .db
            .prepare("SELECT name FROM console_users WHERE id=?")
            .map_err(internal)?;
        for d in access::collect(&self.db, &self.grants, None).map_err(internal)? {
            let owner = lookup
                .query_row(params![d.share, d.hash], |r| r.get::<_, String>(0))
                .optional()
                .map_err(internal)?;
            if !admin && matches!(d.source, access::Source::Member | access::Source::Owner) {
                let display = names
                    .query_row([&owner], |r| r.get::<_, String>(0))
                    .optional()
                    .map_err(internal)?;
                let role = if d.source == access::Source::Owner {
                    "owner"
                } else {
                    &d.role
                };
                rosters
                    .entry(d.share.clone())
                    .or_default()
                    .push(json!({"name":display, "role":role}));
            }
            if admin || owner.as_deref() == me["id"].as_str() {
                let mut item = json!(d);
                item["user"] = json!(owner);
                if d.source == access::Source::Owner {
                    let transfer = self
                        .db
                        .query_row(
                            "SELECT recipient,pending FROM console_owners
                        WHERE share=? AND hash=?",
                            params![d.share, d.hash],
                            |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)),
                        )
                        .optional()
                        .map_err(internal)?;
                    if let Some((recipient, pending)) = transfer {
                        item["inherited"] =
                            json!(me["id"] == recipient && owner.as_ref() == Some(&recipient));
                        item["pending"] = json!(pending);
                    }
                }
                devices.push(item);
            }
        }
        let mut shares = Vec::new();
        for s in report.shares {
            if !admin && !devices.iter().any(|d| d["share"] == s.share) {
                continue;
            }
            let name = self
                .db
                .query_row(
                    "SELECT name FROM console_names WHERE share=?",
                    [&s.share],
                    |r| r.get::<_, String>(0),
                )
                .optional()
                .map_err(internal)?;
            let mut item = json!(s);
            item["name"] = json!(name);
            item["activity"] = json!(s.last_activity());
            if admin {
                item["quota_bytes"] =
                    json!(crate::operations::quota_for(&self.db, &s.share).map_err(internal)?);
            }
            if !admin && s.kind == stats::ShareKind::Folder {
                item["roster"] = json!(rosters.remove(&s.share).unwrap_or_default());
            }
            shares.push(item);
        }
        let mut result = json!({"me":me,"shares":shares,"devices":devices});
        if admin {
            let mut stmt = self
                .db
                .prepare(
                    "SELECT id,name,email,admin,blocked,created FROM console_users
                 ORDER BY name COLLATE NOCASE",
                )
                .map_err(internal)?;
            result["users"] = json!(
                stmt.query_map([], user)
                    .map_err(internal)?
                    .collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(internal)?
            );
            result["database"] = json!(report.database);
            result["operations"] = crate::operations::dashboard(&self.db).map_err(internal)?;
            result["backups"] = json!(self.files()?);
            result["policy"] = json!(retention::Policy::default());
        }
        Ok(result)
    }
}

fn user(r: &rusqlite::Row) -> rusqlite::Result<Value> {
    Ok(
        json!({"id":r.get::<_,String>(0)?,"name":r.get::<_,String>(1)?,"email":r.get::<_,String>(2)?,
        "admin":r.get::<_,bool>(3)?,"blocked":r.get::<_,bool>(4)?,"created":r.get::<_,i64>(5)?}),
    )
}

#[cfg(test)]
mod vendored {
    use sha2::{Digest, Sha256};

    /// SHA-256 of `server/web/qrcode.js`, recorded with its source in `server/web/VENDORED.md`.
    const QRCODE_SHA256: &str = "79ec86f82856005b1c887905cfccfcfbec3821ca61c7fd5a952faa5f778f791c";

    #[test]
    fn qrcode_matches_the_recorded_upstream_release() {
        let actual = crate::backup::hex(&Sha256::digest(include_str!("../web/qrcode.js")));
        assert_eq!(
            actual, QRCODE_SHA256,
            "qrcode.js changed; update server/web/VENDORED.md and QRCODE_SHA256 together"
        );
        assert!(include_str!("../web/VENDORED.md").contains(QRCODE_SHA256));
    }
}

#[cfg(test)]
mod tests;
