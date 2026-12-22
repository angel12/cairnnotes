//! Native account sessions for existing console accounts (Phase 7.2).
//!
//! A native app signs in with a console email and password and receives a
//! short-lived access token plus a rotating refresh token. Only SHA-256 digests
//! of either token are stored. Presenting a refresh token that was already
//! rotated revokes its whole session, because two holders of one refresh token
//! means it leaked. The one exception is a device whose reply was lost: until
//! the replacement pair is used, the token it replaced can be presented again.
//!
//! A session never authorizes the sync protocol. Sync still uses per-device
//! share credentials. A device proves possession of such a credential to link
//! it to its session. Revoking that session then denies the linked member and
//! grant credentials immediately through [`super::check_device`]. Owner
//! credentials are never denied this way, matching the console's refusal to
//! lock an owner out; they are reported as retained so the owner can rotate or
//! transfer them. Revocation never touches browser keys or sealed owner
//! envelopes, so ownership transfer and recovery keep working.
use super::*;
use sha2::{Digest, Sha256};

/// Access tokens are bearer secrets kept in memory by the app.
pub(super) const ACCESS_TTL: i64 = 15 * 60;
/// A refresh token slides forward on every successful rotation.
pub(super) const REFRESH_TTL: i64 = 30 * 24 * 3600;
/// Live sessions per account, including idle ones that have not yet expired.
const SESSION_LIMIT: i64 = 50;

pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS identity_sessions_v1(
            id TEXT PRIMARY KEY, user TEXT NOT NULL, revision INTEGER NOT NULL,
            label TEXT NOT NULL, platform TEXT NOT NULL, created INTEGER NOT NULL,
            seen INTEGER NOT NULL, access TEXT UNIQUE, access_expires INTEGER NOT NULL,
            refresh TEXT UNIQUE, refresh_expires INTEGER NOT NULL, revoked INTEGER
        ) STRICT;
        CREATE INDEX IF NOT EXISTS identity_sessions_user ON identity_sessions_v1(user);
        CREATE TABLE IF NOT EXISTS identity_spent_v1(
            hash TEXT PRIMARY KEY, session TEXT NOT NULL, at INTEGER NOT NULL
        ) STRICT;
        -- Sessions whose newest refresh token has not been used, and the token it
        -- replaced. An older server leaves this row behind when it rotates, so it
        -- counts only while `replacement` is still the session's refresh token.
        CREATE TABLE IF NOT EXISTS identity_unused_v1(
            session TEXT PRIMARY KEY, previous TEXT UNIQUE NOT NULL,
            replacement TEXT NOT NULL
        ) STRICT;
        CREATE TABLE IF NOT EXISTS identity_links_v1(
            share TEXT NOT NULL, hash TEXT NOT NULL, session TEXT NOT NULL,
            user TEXT NOT NULL, owner INTEGER NOT NULL, PRIMARY KEY(share,hash)
        ) STRICT;",
    )
}

/// Whether a credential is linked to a revoked session of the account that
/// still holds it. Reassigning the device to another account clears this.
pub(super) fn revoked_link(db: &Connection, share: &str, hash: &str) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM identity_links_v1 l
            JOIN identity_sessions_v1 s ON s.id=l.session
            JOIN console_devices d ON d.share=l.share AND d.hash=l.hash AND d.user=l.user
            WHERE l.share=? AND l.hash=? AND l.owner=0 AND s.revoked IS NOT NULL)",
        params![share, hash],
        |r| r.get(0),
    )
}

/// Records a 7.3 audit event. Never pass tokens, hashes of bearer secrets,
/// passwords, email addresses or client-chosen names. Refusals go to the separate
/// denial log so they cannot evict other events. A missing table only loses the event.
pub(super) fn audit(
    db: &Connection,
    action: &str,
    actor: Option<&str>,
    share: Option<&str>,
    status: u16,
) {
    if let Err(e) = crate::operations::audit(db, action, actor, share, status) {
        eprintln!("Audit event {action} not recorded: {e}");
    }
}

fn digest(token: &str) -> String {
    crate::backup::hex(&Sha256::digest(token.as_bytes()))
}

fn bearer(headers: &HeaderMap) -> Option<&str> {
    headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .filter(|t| valid_hex(t, 64))
}

fn text<'a>(v: &'a Value, key: &str, fallback: &'a str) -> Result<&'a str, Status> {
    match v.get(key) {
        None | Some(Value::Null) => Ok(fallback),
        Some(_) => {
            let s = required(v, key)?.trim();
            if s.chars().count() > 64 {
                return Err(Status::BAD_REQUEST);
            }
            Ok(s)
        }
    }
}

/// Marks sessions revoked. Returns the shares whose linked credentials were
/// cut off and those whose owner credentials were deliberately retained.
pub(super) fn revoke(db: &Connection, condition: &str, value: &str) -> Result<Value, Status> {
    let now = admin::now();
    let mut stmt = db
        .prepare(&format!(
            "SELECT l.share,l.owner FROM identity_links_v1 l JOIN identity_sessions_v1 s
             ON s.id=l.session WHERE s.revoked IS NULL AND s.{condition}=? ORDER BY l.share"
        ))
        .map_err(internal)?;
    let mut denied = Vec::new();
    let mut retained = Vec::new();
    for row in stmt
        .query_map([value], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?))
        })
        .map_err(internal)?
    {
        let (share, owner) = row.map_err(internal)?;
        if owner {
            retained.push(share)
        } else {
            denied.push(share)
        }
    }
    let n = db
        .execute(
            &format!(
                "UPDATE identity_sessions_v1 SET revoked=?,access=NULL,refresh=NULL
                 WHERE revoked IS NULL AND {condition}=?"
            ),
            params![now, value],
        )
        .map_err(internal)?;
    Ok(json!({"sessions":n,"denied":denied,"retained":retained}))
}

/// Ends every native session of an account removed or blocked in the console.
pub(super) fn end_user(db: &Connection, user: &str) -> Result<(), Status> {
    revoke(db, "user", user).map(|_| ())
}

pub(super) fn sessions(
    db: &Connection,
    user: Option<&str>,
    current: Option<&str>,
) -> Result<Vec<Value>, Status> {
    let now = admin::now();
    let mut stmt = db
        .prepare(
            "SELECT id,user,label,platform,created,seen,revoked,refresh_expires
             FROM identity_sessions_v1 WHERE (?1 IS NULL OR user=?1)
             AND (revoked IS NULL AND refresh_expires>?2 OR coalesce(revoked,0)>?2-7*86400)
             ORDER BY seen DESC LIMIT 500",
        )
        .map_err(internal)?;
    stmt.query_map(params![user, now], |r| {
        let id: String = r.get(0)?;
        let revoked: Option<i64> = r.get(6)?;
        Ok(json!({
            "id": id, "user": r.get::<_,String>(1)?, "label": r.get::<_,String>(2)?,
            "platform": r.get::<_,String>(3)?, "created": r.get::<_,i64>(4)?,
            "seen": r.get::<_,i64>(5)?, "revoked": revoked,
            "active": revoked.is_none() && r.get::<_,i64>(7)? > now,
            "current": current == Some(id.as_str()),
        }))
    })
    .map_err(internal)?
    .collect::<rusqlite::Result<_>>()
    .map_err(internal)
}

struct Caller {
    user: String,
    session: String,
}

fn issue(db: &Connection, session: &str) -> Result<Value, Status> {
    let (access, refresh) = (random()?, random()?);
    let now = admin::now();
    db.execute(
        "UPDATE identity_sessions_v1 SET access=?,access_expires=?,refresh=?,refresh_expires=?,seen=?
         WHERE id=? AND revoked IS NULL",
        params![digest(&access), now + ACCESS_TTL, digest(&refresh), now + REFRESH_TTL, now, session],
    )
    .map_err(internal)?;
    Ok(json!({"session":session,"access":access,"refresh":refresh,
        "access_expires":now + ACCESS_TTL,"refresh_expires":now + REFRESH_TTL}))
}

fn profile(db: &Connection, user: &str) -> Result<Value, Status> {
    db.query_row(
        "SELECT id,name,email,admin FROM console_users WHERE id=?",
        [user],
        |r| {
            Ok(
                json!({"id":r.get::<_,String>(0)?,"name":r.get::<_,String>(1)?,
            "email":r.get::<_,String>(2)?,"admin":r.get::<_,bool>(3)?}),
            )
        },
    )
    .map_err(internal)
}

impl Console {
    fn caller(&self, headers: &HeaderMap) -> Result<Caller, Status> {
        let token = bearer(headers).ok_or(Status::UNAUTHORIZED)?;
        self.db
            .query_row(
                "SELECT s.user,s.id FROM identity_sessions_v1 s JOIN console_users u ON u.id=s.user
                 WHERE s.access=? AND s.access_expires>? AND s.revoked IS NULL
                 AND u.revision=s.revision AND u.blocked=0",
                params![digest(token), admin::now()],
                |r| {
                    Ok(Caller {
                        user: r.get(0)?,
                        session: r.get(1)?,
                    })
                },
            )
            .optional()
            .map_err(internal)?
            .ok_or(Status::UNAUTHORIZED)
    }

    pub(super) fn native(&mut self, headers: &HeaderMap, v: &Value, client: &str) -> Reply {
        let action = required(v, "action")?;
        match action {
            "signin" => return self.sign_in(v, client),
            "refresh" => return self.refresh(v, client),
            _ => {}
        }
        let caller = match self.caller(headers) {
            Ok(c) => c,
            // The action is client-chosen and unauthenticated: record a fixed label.
            Err(Status::UNAUTHORIZED) => {
                return Err(self.refuse("account.unauthenticated", None, client));
            }
            Err(status) => return Err(status),
        };
        let result = self.authorized(action, v, &caller);
        let share = v["share"].as_str().filter(|s| valid_id(s));
        if action != "shares" && action != "sessions" && action != "me" {
            let status = result.as_ref().map_or_else(|s| s.as_u16(), |_| 200);
            let action = match action {
                "revoke" => "account.revoke",
                "signout" => "account.signout",
                "link" => "account.link",
                _ => "account.unknown",
            };
            audit(&self.db, action, Some(&caller.user), share, status);
        }
        result
    }

    fn authorized(&mut self, action: &str, v: &Value, c: &Caller) -> Reply {
        let now = admin::now();
        // The device has its new pair, so the token before it is now spent.
        self.db
            .execute(
                "DELETE FROM identity_unused_v1 WHERE session=?",
                [&c.session],
            )
            .map_err(internal)?;
        self.db
            .execute(
                "UPDATE identity_sessions_v1 SET seen=? WHERE id=?",
                params![now, c.session],
            )
            .map_err(internal)?;
        match action {
            "me" => Ok(json!({"user":profile(&self.db, &c.user)?,"session":c.session})),
            "sessions" => {
                Ok(json!({"sessions":sessions(&self.db, Some(&c.user), Some(&c.session))?}))
            }
            "revoke" => {
                let id = required(v, "id")?;
                let owned: bool = self
                    .db
                    .query_row(
                        "SELECT EXISTS(SELECT 1 FROM identity_sessions_v1 WHERE id=? AND user=?)",
                        params![id, c.user],
                        |r| r.get(0),
                    )
                    .map_err(internal)?;
                if !owned {
                    return Err(Status::NOT_FOUND);
                }
                revoke(&self.db, "id", id)
            }
            "signout" => {
                // A device signing out of its account keeps syncing unless asked.
                if v["credentials"].as_bool() != Some(true) {
                    self.db
                        .execute(
                            "DELETE FROM identity_links_v1 WHERE session=?",
                            [&c.session],
                        )
                        .map_err(internal)?;
                }
                revoke(&self.db, "id", &c.session)
            }
            "shares" => self.discover(c),
            "link" => self.link_session(v, c),
            _ => Err(Status::BAD_REQUEST),
        }
    }

    fn sign_in(&mut self, v: &Value, client: &str) -> Reply {
        let now = admin::now();
        let account = v["email"].as_str().map(super::limits::account_key);
        if !self.limits.allows(now, client, account.as_deref()) {
            audit(&self.db, "account.signin", None, None, 429);
            return Err(Status::TOO_MANY_REQUESTS);
        }
        let label = text(v, "label", "Cairn device")?.to_owned();
        let platform = text(v, "platform", "unknown")?.to_owned();
        let (user, revision) = match self.authenticate(v, client)? {
            Ok(found) => found,
            Err(user) => {
                audit(&self.db, "account.signin", user.as_deref(), None, 401);
                return Err(Status::UNAUTHORIZED);
            }
        };
        let live: i64 = self
            .db
            .query_row(
                "SELECT count(*) FROM identity_sessions_v1 WHERE user=? AND revoked IS NULL AND refresh_expires>?",
                params![user, now],
                |r| r.get(0),
            )
            .map_err(internal)?;
        if live >= SESSION_LIMIT {
            audit(&self.db, "account.signin", Some(&user), None, 429);
            return Err(Status::TOO_MANY_REQUESTS);
        }
        let session = random()?[..32].to_owned();
        self.db
            .execute(
                "INSERT INTO identity_sessions_v1(id,user,revision,label,platform,created,seen,
                 access_expires,refresh_expires) VALUES(?,?,?,?,?,?,?,0,0)",
                params![session, user, revision, label, platform, now, now],
            )
            .map_err(internal)?;
        let mut tokens = issue(&self.db, &session)?;
        tokens["user"] = profile(&self.db, &user)?;
        audit(&self.db, "account.signin", Some(&user), None, 200);
        Ok(tokens)
    }

    /// Answers an unknown or ended token. Only refusals within the address's
    /// budget are audited, so a flood cannot keep the database writing. The
    /// answer stays 401, on which an app with an expired access token refreshes.
    fn refuse(&mut self, action: &str, actor: Option<&str>, client: &str) -> Status {
        if self.limits.refuse_token(admin::now(), client) {
            audit(&self.db, action, actor, None, 401);
        }
        Status::UNAUTHORIZED
    }

    fn refresh(&mut self, v: &Value, client: &str) -> Reply {
        let token = v["refresh"]
            .as_str()
            .filter(|t| valid_hex(t, 64))
            .ok_or(Status::BAD_REQUEST)?;
        let hash = digest(token);
        let now = admin::now();
        // Turn away unknown and ended tokens before taking the write lock.
        let (user, usable): (Option<String>, bool) = self
            .db
            .query_row(
                "SELECT max(user),coalesce(max(usable),0) FROM (
                   SELECT s.user,s.refresh_expires>?1 AND u.revision=s.revision AND u.blocked=0 usable
                   FROM identity_sessions_v1 s JOIN console_users u ON u.id=s.user
                   WHERE s.revoked IS NULL AND (s.refresh=?2
                     OR s.refresh=(SELECT replacement FROM identity_unused_v1 WHERE previous=?2))
                   UNION ALL
                   SELECT s.user,1 FROM identity_spent_v1 p JOIN identity_sessions_v1 s ON s.id=p.session
                   WHERE p.hash=?2 AND s.revoked IS NULL
                     AND NOT EXISTS(SELECT 1 FROM identity_unused_v1
                                    WHERE previous=?2
                                      AND (replacement=s.refresh OR s.refresh IS NULL)))",
                params![now, hash],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(internal)?;
        if !usable {
            return Err(self.refuse("account.refresh", user.as_deref(), client));
        }
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(internal)?;
        let row = tx
            .query_row(
                "SELECT s.id,s.user,s.refresh_expires>?1 AND u.revision=s.revision AND u.blocked=0
                 FROM identity_sessions_v1 s JOIN console_users u ON u.id=s.user
                 WHERE s.revoked IS NULL AND (s.refresh=?2
                   OR s.refresh=(SELECT replacement FROM identity_unused_v1 WHERE previous=?2))",
                params![now, hash],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, bool>(2)?,
                    ))
                },
            )
            .optional()
            .map_err(internal)?;
        let Some((session, user, valid)) = row else {
            let spent = tx
                .query_row(
                    "SELECT s.id,s.user FROM identity_spent_v1 p JOIN identity_sessions_v1 s ON s.id=p.session
                     WHERE p.hash=?",
                    [&hash],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
                )
                .optional()
                .map_err(internal)?;
            if let Some((session, user)) = spent {
                // Replay of a rotated token: both copies lose the session.
                revoke(&tx, "id", &session)?;
                audit(&tx, "account.refresh_reuse", Some(&user), None, 401);
                tx.commit().map_err(internal)?;
            } else {
                audit(&tx, "account.refresh", None, None, 401);
                tx.commit().map_err(internal)?;
            }
            return Err(Status::UNAUTHORIZED);
        };
        if !valid {
            audit(&tx, "account.refresh", Some(&user), None, 401);
            tx.commit().map_err(internal)?;
            return Err(Status::UNAUTHORIZED);
        }
        // When a reply was lost this also spends its never-used refresh token, so
        // anyone who does hold that reply is still detected. A repeat restarts the
        // time its token is remembered.
        tx.execute(
            "INSERT OR REPLACE INTO identity_spent_v1
             SELECT ?1,?2,?3 UNION SELECT refresh,id,?3 FROM identity_sessions_v1 WHERE id=?2",
            params![hash, session, now],
        )
        .map_err(internal)?;
        // Spent hashes outlive any refresh token they could be confused with.
        tx.execute(
            "DELETE FROM identity_spent_v1 WHERE at<?",
            [now - REFRESH_TTL],
        )
        .map_err(internal)?;
        let tokens = issue(&tx, &session)?;
        tx.execute(
            "INSERT OR REPLACE INTO identity_unused_v1
             SELECT id,?,refresh FROM identity_sessions_v1 WHERE id=?",
            params![hash, session],
        )
        .map_err(internal)?;
        audit(&tx, "account.refresh", Some(&user), None, 200);
        tx.commit().map_err(internal)?;
        Ok(tokens)
    }

    fn link_session(&mut self, v: &Value, c: &Caller) -> Reply {
        let share = required(v, "share")?.to_owned();
        let token = required(v, "token")?;
        if !valid_id(&share) || !valid_hex(&token.to_ascii_lowercase(), 64) {
            return Err(Status::BAD_REQUEST);
        }
        let hash = digest(token);
        // Possession of a revoked credential must not undo its revocation.
        // Only an administrator's reassignment clears it.
        if revoked_link(&self.db, &share, &hash).map_err(internal)? {
            return Err(Status::CONFLICT);
        }
        // Proof of possession binds the credential to this account, exactly as
        // the console does. A credential owned by another account conflicts.
        self.link(&json!({"share":share,"token":token}), &c.user, false)?;
        let original = crate::load_grants(&self.grants)
            .map_err(internal)?
            .into_iter()
            .find(|g| g.owner && g.share == share)
            .map(|g| g.token_hash);
        let owner = match original {
            Some(original) => effective(&self.db, &share, &original).map_err(internal)? == hash,
            None => false,
        };
        self.db
            .execute(
                "INSERT INTO identity_links_v1 VALUES(?,?,?,?,?)
                 ON CONFLICT(share,hash) DO UPDATE SET session=excluded.session,
                 user=excluded.user, owner=excluded.owner",
                params![share, hash, c.session, c.user, owner],
            )
            .map_err(internal)?;
        Ok(json!({"share":share,"owner":owner}))
    }

    /// Shares reachable through credentials already linked to this account.
    /// The server has no folder keys; a new device still pairs or claims an
    /// invitation, then links its own credential.
    fn discover(&self, c: &Caller) -> Reply {
        let mut shares: Vec<Value> = Vec::new();
        let mut owners = self
            .db
            .prepare("SELECT user FROM console_devices WHERE share=? AND hash=?")
            .map_err(internal)?;
        let mut linked = self
            .db
            .prepare(
                "SELECT s.label, s.id=? FROM identity_links_v1 l JOIN identity_sessions_v1 s
                 ON s.id=l.session WHERE l.share=? AND l.hash=? AND l.user=? AND s.revoked IS NULL",
            )
            .map_err(internal)?;
        let mut names = self
            .db
            .prepare("SELECT name FROM console_names WHERE share=?")
            .map_err(internal)?;
        for d in access::collect(&self.db, &self.grants, None).map_err(internal)? {
            let Some(hash) = d.hash.as_deref() else {
                continue;
            };
            let user = owners
                .query_row(params![d.share, hash], |r| r.get::<_, String>(0))
                .optional()
                .map_err(internal)?;
            if user.as_deref() != Some(c.user.as_str()) {
                continue;
            }
            let session = linked
                .query_row(params![c.session, d.share, hash, c.user], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?))
                })
                .optional()
                .map_err(internal)?;
            let role = if d.source == access::Source::Owner {
                "owner"
            } else {
                d.role.as_str()
            };
            let device = json!({"hash":hash,"role":role,"label":d.label,
                "last_seen":d.last_seen,"session":session.as_ref().map(|s|&s.0),
                "this_device":session.as_ref().is_some_and(|s|s.1)});
            if let Some(entry) = shares.iter_mut().find(|s| s["share"] == d.share) {
                if let Some(list) = entry["devices"].as_array_mut() {
                    list.push(device);
                }
                continue;
            }
            let name = names
                .query_row([&d.share], |r| r.get::<_, String>(0))
                .optional()
                .map_err(internal)?;
            let folder = matches!(d.source, access::Source::Owner | access::Source::Member);
            shares.push(json!({"share":d.share,"name":name,
                "kind":if folder {"folder"} else {"private"},"devices":[device]}));
        }
        Ok(json!({"shares":shares}))
    }
}

/// Signs every native session of an account out without revoking linked
/// credentials, for password, profile and block changes.
pub(super) fn expire_user(db: &Connection, user: &str) -> Result<(), Status> {
    db.execute(
        "UPDATE identity_sessions_v1 SET access=NULL,refresh=NULL,access_expires=0,refresh_expires=0
         WHERE user=? AND revoked IS NULL",
        [user],
    )
    .map_err(internal)?;
    Ok(())
}
