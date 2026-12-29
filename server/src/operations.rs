//! Operational controls: health, Prometheus metrics, JSON monitoring, the audit log and
//! per-share storage quotas.
//!
//! * The main router handles `GET /healthz` for internal readiness checks.
//! * `GET /metrics`, `GET /ops/v1/status` and `GET /ops/v1/audit` require
//!   `Authorization: Bearer $CAIRN_METRICS_TOKEN`; without that variable they answer 404.
//! * `CAIRN_QUOTAS` names a JSON file (`{"default": bytes, "shares": {id: bytes}}`) that
//!   replaces the stored quotas at startup. Quotas and usage accounting live in SQLite
//!   triggers, so every writer is bound by them.
mod metrics;
mod schema;

use axum::{
    Json, Router,
    extract::{Query, Request, State},
    http::{HeaderMap, StatusCode, header},
    middleware::Next,
    response::{IntoResponse, Response},
    routing::get,
};
use rusqlite::{Connection, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock, atomic::Ordering::Relaxed},
    time::Instant,
};
use subtle::ConstantTimeEq;

#[cfg(test)]
use schema::{AUDIT_KEEP, DENIALS_KEEP, recount};
pub use schema::{
    DEFAULT_SHARE, QuotaConfig, apply_quotas, audit, default_quota, initialize, quota_for,
    sqlite_status,
};

/// Minimum length of `CAIRN_METRICS_TOKEN`.
const MIN_TOKEN: usize = 32;
/// Audit rows returned by default and at most.
const AUDIT_DEFAULT: i64 = 100;
const AUDIT_MAX: i64 = 1000;
/// Audit rows included in the browser dashboard.
const DASHBOARD_AUDIT: i64 = 50;
/// Shares listed in `/ops/v1/status`, largest first.
const STATUS_SHARES: i64 = 20;
/// Denial audit writes waiting for the database at once. Further denials are
/// counted in `cairn_audit_dropped_total` but not recorded, so a flood cannot
/// queue blocking tasks without bound.
const AUDIT_QUEUE: usize = 32;

/// Denial audit writes queued or running.
static AUDIT_PENDING: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// Releases one `AUDIT_PENDING` place when the write finishes or is abandoned.
struct Queued;

impl Drop for Queued {
    fn drop(&mut self) {
        AUDIT_PENDING.fetch_sub(1, Relaxed);
    }
}

/// Takes a place in the denial audit queue, if one is free.
fn enqueue() -> Option<Queued> {
    AUDIT_PENDING
        .try_update(Relaxed, Relaxed, |n| (n < AUDIT_QUEUE).then_some(n + 1))
        .ok()
        .map(|_| Queued)
}

struct Ops {
    db: Mutex<Connection>,
    path: PathBuf,
    /// SHA-256 of the monitoring token, hex encoded.
    token: Option<String>,
    started: Instant,
}

/// Set by `routes`; lets `observe` write denial audit rows.
static OPS: OnceLock<Arc<Ops>> = OnceLock::new();

/// Builds the monitoring routes and applies `CAIRN_QUOTAS`.
///
/// # Errors
/// Fails when the database cannot be opened, the quota file is invalid or the
/// monitoring token is too short.
pub fn routes(path: PathBuf) -> Result<Router, Box<dyn std::error::Error>> {
    let db = crate::admin::open(&path)?;
    if let Some(file) = std::env::var_os("CAIRN_QUOTAS").filter(|v| !v.is_empty()) {
        let bytes = std::fs::read(&file).map_err(|e| {
            format!(
                "reading CAIRN_QUOTAS {}: {e}",
                PathBuf::from(&file).display()
            )
        })?;
        let config = QuotaConfig::parse(&bytes).map_err(|e| format!("CAIRN_QUOTAS: {e:#}"))?;
        apply_quotas(&db, &config)?;
    }
    let token = match std::env::var("CAIRN_METRICS_TOKEN") {
        Ok(t) if t.is_empty() => None,
        Ok(t) if t.len() < MIN_TOKEN => {
            return Err(
                format!("CAIRN_METRICS_TOKEN needs at least {MIN_TOKEN} characters").into(),
            );
        }
        Ok(t) => Some(crate::backup::hex(&Sha256::digest(t.as_bytes()))),
        Err(_) => None,
    };
    let ops = Arc::new(Ops {
        db: Mutex::new(db),
        path,
        token,
        started: Instant::now(),
    });
    let _ = OPS.set(ops.clone());
    Ok(Router::new()
        .route("/metrics", get(prometheus))
        .route("/ops/v1/status", get(status))
        .route("/ops/v1/audit", get(audit_tail))
        .with_state(ops))
}

/// Marks a response whose handler already decided whether to audit the refusal.
#[derive(Clone, Copy)]
pub struct Audited;

/// Dropping a pending response future must also release its gauge entry.
struct InFlight;

impl Drop for InFlight {
    fn drop(&mut self) {
        metrics::IN_FLIGHT.fetch_sub(1, Relaxed);
    }
}

/// Middleware counting every request and auditing denials and quota refusals.
pub async fn observe(request: Request, next: Next) -> Response {
    let started = Instant::now();
    let (route, share) = metrics::classify(request.uri().path());
    let share = share.map(str::to_owned);
    let method = request.method().as_str().to_ascii_lowercase();
    let actor = actor(request.headers());
    metrics::IN_FLIGHT.fetch_add(1, Relaxed);
    let in_flight = InFlight;
    let response = next.run(request).await;
    drop(in_flight);
    let status = response.status().as_u16();
    metrics::record(route, status, started.elapsed());
    if matches!(status, 401 | 403 | 507)
        && response.extensions().get::<Audited>().is_none()
        && let Some(ops) = OPS.get().cloned()
    {
        let action = format!("http.{}.{method}", metrics::ROUTES[route]);
        let Some(queued) = enqueue() else {
            metrics::AUDIT_DROPPED.fetch_add(1, Relaxed);
            return response;
        };
        tokio::task::spawn_blocking(move || {
            let _queued = queued;
            let result = ops
                .db
                .lock()
                .map_err(|_| "poisoned".to_owned())
                .and_then(|db| {
                    audit(&db, &action, actor.as_deref(), share.as_deref(), status)
                        .map_err(|e| e.to_string())
                });
            if let Err(err) = result {
                eprintln!("Audit write failed: {err}");
            }
        });
    }
    response
}

/// The first 16 hex digits of the bearer token's SHA-256: matches a grant's `token_hash`
/// prefix without storing anything usable as a credential.
fn actor(headers: &HeaderMap) -> Option<String> {
    let token = headers
        .get(header::AUTHORIZATION)?
        .to_str()
        .ok()?
        .strip_prefix("Bearer ")?;
    Some(crate::backup::hex(&Sha256::digest(token.as_bytes()))[..16].to_owned())
}

/// Data for the browser console's operations panel.
///
/// # Errors
/// Fails when the audit or quota tables cannot be read.
pub fn dashboard(db: &Connection) -> anyhow::Result<Value> {
    Ok(json!({
        "requests": metrics::requests(),
        "errors": metrics::errors(),
        "quota_bytes": default_quota(db)?,
        "total_quota_bytes": schema::exact_quota(db, schema::TOTAL_SHARE)?,
        "payload_bytes": db.query_row("SELECT coalesce(sum(bytes),0) FROM share_usage_v1", [], |r| r.get::<_, i64>(0))?,
        "audit": recent_audit(db, DASHBOARD_AUDIT, None)?,
    }))
}

/// Newest rows of the audit log and the separate denial log, merged.
fn recent_audit(db: &Connection, limit: i64, share: Option<&str>) -> rusqlite::Result<Vec<Value>> {
    db.prepare(
        "SELECT at,action,actor,share,status FROM (
           SELECT at,action,actor,share,status,rowid n,1 log FROM audit_v1 WHERE ?2 IS NULL OR share=?2
           UNION ALL
           SELECT at,action,actor,share,status,rowid n,0 log FROM audit_denials_v1 WHERE ?2 IS NULL OR share=?2)
         ORDER BY at DESC, log DESC, n DESC LIMIT ?1",
    )?
    .query_map(params![limit, share], |r| {
        Ok(json!({
            "at": r.get::<_, i64>(0)?,
            "action": r.get::<_, String>(1)?,
            "actor": r.get::<_, Option<String>>(2)?,
            "share": r.get::<_, Option<String>>(3)?,
            "status": r.get::<_, i64>(4)?,
        }))
    })?
    .collect()
}

fn no_store(status: StatusCode, content_type: &'static str, body: String) -> Response {
    (
        status,
        [
            (header::CONTENT_TYPE, content_type),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body,
    )
        .into_response()
}

impl Ops {
    fn authorize(&self, headers: &HeaderMap) -> Result<(), StatusCode> {
        let expected = self.token.as_ref().ok_or(StatusCode::NOT_FOUND)?;
        let presented = headers
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .ok_or(StatusCode::UNAUTHORIZED)?;
        let digest = crate::backup::hex(&Sha256::digest(presented.as_bytes()));
        if bool::from(digest.as_bytes().ct_eq(expected.as_bytes())) {
            Ok(())
        } else {
            Err(StatusCode::UNAUTHORIZED)
        }
    }

    /// Runs `work` with the database on a blocking thread.
    async fn with_db<T: Send + 'static>(
        self: Arc<Self>,
        work: impl FnOnce(&Ops, &Connection) -> rusqlite::Result<T> + Send + 'static,
    ) -> Result<T, StatusCode> {
        tokio::task::spawn_blocking(move || {
            let db = self
                .db
                .lock()
                .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
            work(&self, &db).map_err(|err| {
                eprintln!("Operations query failed: {err}");
                schema::sqlite_status(err)
            })
        })
        .await
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
    }

    /// Report the WAL separately as well as in the existing combined gauge.
    fn file_bytes(&self) -> (u64, u64) {
        let mut wal = self.path.as_os_str().to_owned();
        wal.push("-wal");
        let wal_bytes = std::fs::metadata(wal).map_or(0, |m| m.len());
        let main_bytes = std::fs::metadata(&self.path).map_or(0, |m| m.len());
        (main_bytes + wal_bytes, wal_bytes)
    }
}

/// Storage-wide figures shared by `/metrics` and `/ops/v1/status`.
struct Storage {
    bytes: i64,
    shares: i64,
    near_quota: i64,
    over_quota: i64,
    audit_rows: i64,
    default_quota: Option<i64>,
    total_quota: Option<i64>,
}

fn storage(db: &Connection) -> rusqlite::Result<Storage> {
    let (bytes, shares, near_quota, over_quota) = db.query_row(
        "WITH q AS (SELECT u.share, u.bytes, coalesce(
            (SELECT max_bytes FROM quotas_v1 WHERE share=u.share),
            (SELECT max_bytes FROM quotas_v1 WHERE share=?1)) lim FROM share_usage_v1 u)
         SELECT coalesce(SUM(bytes),0), COUNT(*),
           coalesce(SUM(lim IS NOT NULL AND bytes*10 >= lim*9),0),
           coalesce(SUM(lim IS NOT NULL AND bytes > lim),0) FROM q",
        [DEFAULT_SHARE],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )?;
    Ok(Storage {
        bytes,
        shares,
        near_quota,
        over_quota,
        audit_rows: db.query_row(
            "SELECT (SELECT COUNT(*) FROM audit_v1) + (SELECT COUNT(*) FROM audit_denials_v1)",
            [],
            |r| r.get(0),
        )?,
        default_quota: default_quota(db)?,
        total_quota: schema::exact_quota(db, schema::TOTAL_SHARE)?,
    })
}

async fn prometheus(State(ops): State<Arc<Ops>>, headers: HeaderMap) -> Response {
    if let Err(status) = ops.authorize(&headers) {
        return status.into_response();
    }
    let result = ops
        .with_db(|ops, db| Ok((storage(db)?, ops.file_bytes(), ops.started.elapsed())))
        .await;
    let Ok((s, (file_bytes, wal_bytes), uptime)) = result else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let mut out = String::new();
    metrics::render(&mut out);
    let mut gauges = vec![
        ("cairn_up", "Whether the server can read its database.", 1.0),
        (
            "cairn_uptime_seconds",
            "Seconds since the server started.",
            uptime.as_secs_f64(),
        ),
        (
            "cairn_storage_payload_bytes",
            "Stored operation and live payload bytes.",
            s.bytes as f64,
        ),
        (
            "cairn_database_file_bytes",
            "Database and WAL file size.",
            file_bytes as f64,
        ),
        (
            "cairn_database_wal_bytes",
            "Length of the SQLite write-ahead log in bytes.",
            wal_bytes as f64,
        ),
        (
            "cairn_shares_with_data",
            "Shares storing at least one byte.",
            s.shares as f64,
        ),
        (
            "cairn_shares_near_quota",
            "Shares at 90% or more of their quota.",
            s.near_quota as f64,
        ),
        (
            "cairn_shares_over_quota",
            "Shares above their quota (quota lowered after growth).",
            s.over_quota as f64,
        ),
        (
            "cairn_audit_rows",
            "Rows in the audit log.",
            s.audit_rows as f64,
        ),
    ];
    if let Some(limit) = s.default_quota {
        gauges.push((
            "cairn_quota_default_bytes",
            "Default per-share quota.",
            limit as f64,
        ));
    }
    if let Some(limit) = s.total_quota {
        gauges.push((
            "cairn_quota_total_bytes",
            "Combined payload quota across all shares.",
            limit as f64,
        ));
    }
    for (name, help, value) in gauges {
        out.push_str(&format!(
            "# HELP {name} {help}\n# TYPE {name} gauge\n{name} {value}\n"
        ));
    }
    no_store(
        StatusCode::OK,
        "text/plain; version=0.0.4; charset=utf-8",
        out,
    )
}

async fn status(State(ops): State<Arc<Ops>>, headers: HeaderMap) -> Response {
    if let Err(status) = ops.authorize(&headers) {
        return status.into_response();
    }
    let result = ops
        .with_db(|ops, db| {
            let s = storage(db)?;
            let (file_bytes, wal_bytes) = ops.file_bytes();
            let shares: Vec<Value> = db
                .prepare("SELECT share, bytes FROM share_usage_v1 ORDER BY bytes DESC LIMIT ?1")?
                .query_map([STATUS_SHARES], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()?
                .into_iter()
                .map(|(share, bytes)| {
                    let quota = quota_for(db, &share)?;
                    Ok(json!({
                        "share": share,
                        "bytes": bytes,
                        "quota_bytes": quota,
                        "percent": quota.filter(|q| *q > 0).map(|q| (bytes as f64 * 100.0 / q as f64).round()),
                    }))
                })
                .collect::<rusqlite::Result<_>>()?;
            Ok(json!({
                "status": "ok",
                "uptime_seconds": ops.started.elapsed().as_secs(),
                "requests": metrics::requests(),
                "errors": metrics::errors(),
                "denied": metrics::DENIED.load(Relaxed),
                "quota_rejections": metrics::QUOTA_REJECTIONS.load(Relaxed),
                "in_flight": metrics::IN_FLIGHT.load(Relaxed),
                "latency_seconds": metrics::latency(),
                "storage": {
                    "payload_bytes": s.bytes,
                    "database_file_bytes": file_bytes,
                    "wal_bytes": wal_bytes,
                    "shares_with_data": s.shares,
                    "shares_near_quota": s.near_quota,
                    "shares_over_quota": s.over_quota,
                    "largest_shares": shares,
                },
                "quota_bytes": s.default_quota,
                "total_quota_bytes": s.total_quota,
                "audit_rows": s.audit_rows,
            }))
        })
        .await;
    match result {
        Ok(body) => ([(header::CACHE_CONTROL, "no-store")], Json(body)).into_response(),
        Err(status) => status.into_response(),
    }
}

async fn audit_tail(
    State(ops): State<Arc<Ops>>,
    headers: HeaderMap,
    Query(query): Query<HashMap<String, String>>,
) -> Response {
    if let Err(status) = ops.authorize(&headers) {
        return status.into_response();
    }
    let limit = match query.get("limit").map(|l| l.parse::<i64>()) {
        None => AUDIT_DEFAULT,
        Some(Ok(n)) if (1..=AUDIT_MAX).contains(&n) => n,
        Some(_) => return StatusCode::BAD_REQUEST.into_response(),
    };
    let share = query.get("share").cloned();
    if share
        .as_deref()
        .is_some_and(|s| s != DEFAULT_SHARE && s != schema::TOTAL_SHARE && !crate::valid_id(s))
    {
        return StatusCode::BAD_REQUEST.into_response();
    }
    match ops
        .with_db(move |_, db| recent_audit(db, limit, share.as_deref()))
        .await
    {
        Ok(rows) => (
            [(header::CACHE_CONTROL, "no-store")],
            Json(json!({ "audit": rows })),
        )
            .into_response(),
        Err(status) => status.into_response(),
    }
}

#[cfg(test)]
mod tests;
