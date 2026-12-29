use super::*;
use crate::tests::database;
use axum::http::StatusCode;

const A: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const B: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

fn append(db: &Connection, share: &str, seq: i64, bytes: usize) -> rusqlite::Result<usize> {
    db.execute(
        "INSERT INTO ops(share,id,seq,envelope) VALUES(?1,?2,?3,?4)",
        params![share, format!("{seq:032x}"), seq, vec![7u8; bytes]],
    )
}

fn usage(db: &Connection, share: &str) -> i64 {
    db.query_row(
        "SELECT coalesce((SELECT bytes FROM share_usage_v1 WHERE share=?1),0)",
        [share],
        |r| r.get(0),
    )
    .unwrap()
}

#[test]
fn quotas_bound_ops_and_live_payloads_together() {
    let db = database();
    let config = QuotaConfig::parse(
        br#"{"default":100,"shares":{"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb":1000}}"#,
    )
    .unwrap();
    apply_quotas(&db, &config).unwrap();
    append(&db, A, 1, 60).unwrap();
    db.execute(
        "INSERT INTO live_ops_v1(share,room,seq,id,data) VALUES(?1,'r',1,'x',?2)",
        params![A, vec![1u8; 40]],
    )
    .unwrap();
    assert_eq!(usage(&db, A), 100);
    let refused = append(&db, A, 2, 1).unwrap_err();
    assert_eq!(sqlite_status(refused), StatusCode::INSUFFICIENT_STORAGE);
    let refused = db
        .execute(
            "INSERT INTO live_ops_v1(share,room,seq,id,data) VALUES(?1,'r',2,'y',x'00')",
            [A],
        )
        .unwrap_err();
    assert_eq!(sqlite_status(refused), StatusCode::INSUFFICIENT_STORAGE);
    // A per-share override wins over the default.
    append(&db, B, 1, 900).unwrap();
    assert_eq!(quota_for(&db, B).unwrap(), Some(1000));
    // Deleting data (retention, compaction) frees budget.
    db.execute("DELETE FROM ops WHERE share=?1", [A]).unwrap();
    assert_eq!(usage(&db, A), 40);
    append(&db, A, 2, 60).unwrap();
    // Removing every quota lifts the limit.
    apply_quotas(&db, &QuotaConfig::default()).unwrap();
    append(&db, A, 3, 10_000).unwrap();
    assert_eq!(default_quota(&db).unwrap(), None);
}

#[test]
fn total_budget_includes_existing_shares_live_rooms_and_overrides() {
    let db = database();
    append(&db, A, 1, 60).unwrap();
    let config =
        QuotaConfig::parse(br#"{"total":100,"shares":{"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb":500}}"#)
            .unwrap();
    apply_quotas(&db, &config).unwrap();
    let live = "INSERT INTO live_ops_v1(share,room,seq,id,data) VALUES(?1,'r',1,'x',?2)";
    let refused = db.execute(live, params![B, vec![1u8; 41]]).unwrap_err();
    assert_eq!(sqlite_status(refused), StatusCode::INSUFFICIENT_STORAGE);
    db.execute(live, params![B, vec![1u8; 40]]).unwrap();
    assert_eq!(
        sqlite_status(append(&db, B, 1, 1).unwrap_err()),
        StatusCode::INSUFFICIENT_STORAGE
    );
    apply_quotas(&db, &QuotaConfig::parse(br#"{"total":50}"#).unwrap()).unwrap();
    assert_eq!(storage(&db).unwrap().bytes, 100);
    db.execute("DELETE FROM ops WHERE share=?1", [A]).unwrap();
    append(&db, B, 1, 10).unwrap();
    apply_quotas(&db, &QuotaConfig::default()).unwrap();
    append(&db, A, 1, 100).unwrap();
    assert!(QuotaConfig::parse(br#"{"total":9223372036854775808}"#).is_err());
}

#[test]
fn other_errors_keep_their_status() {
    let db = database();
    append(&db, A, 1, 30).unwrap();
    let duplicate = append(&db, A, 1, 30).unwrap_err();
    assert_eq!(sqlite_status(duplicate), StatusCode::INTERNAL_SERVER_ERROR);
    assert_eq!(
        sqlite_status(rusqlite::Error::QueryReturnedNoRows),
        StatusCode::INTERNAL_SERVER_ERROR
    );
}

#[test]
fn recount_and_migration_match_stored_payloads() {
    let db = database();
    append(&db, A, 1, 33).unwrap();
    db.execute("UPDATE share_usage_v1 SET bytes=1", []).unwrap();
    recount(&db).unwrap();
    assert_eq!(usage(&db, A), 33);
    // A store created before this module is counted once on first initialization.
    let old = database();
    let triggers: Vec<String> = old
        .prepare(
            "SELECT name FROM sqlite_master WHERE type='trigger' AND sql LIKE '%share_usage_v1%'",
        )
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    for name in triggers {
        old.execute_batch(&format!("DROP TRIGGER {name}")).unwrap();
    }
    old.execute_batch("DROP TABLE IF EXISTS share_usage_v1")
        .unwrap();
    append(&old, B, 1, 50).unwrap();
    initialize(&old).unwrap();
    assert_eq!(usage(&old, B), 50);
}

#[test]
fn triggers_audit_sensitive_changes_and_cap_the_log() {
    let db = database();
    append(&db, A, 1, 30).unwrap();
    append(&db, A, 2, 30).unwrap();
    db.execute(
        "INSERT INTO checkpoints_v1(share,base,snapshot,created) VALUES(?1,'b','s',0)",
        [A],
    )
    .unwrap();
    db.execute(
        "INSERT INTO members_v1(share,id,label,role,expires,wrapped) VALUES(?1,'m','l','viewer',0,'w')",
        [A],
    )
    .unwrap();
    db.execute("DELETE FROM members_v1 WHERE share=?1", [A])
        .unwrap();
    audit(&db, "console.login", Some("user-1"), None, 200).unwrap();
    let board = dashboard(&db).unwrap();
    let actions: Vec<&str> = board["audit"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["action"].as_str().unwrap())
        .collect();
    assert_eq!(
        actions,
        [
            "console.login",
            "member.remove",
            "member.add",
            "checkpoint.create"
        ]
    );
    assert_eq!(board["audit"][0]["actor"], "user-1");
    assert!(board["quota_bytes"].is_null());
    assert!(board["requests"].is_u64() && board["errors"].is_u64());
    for _ in 0..(AUDIT_KEEP + 600) {
        audit(&db, "load", None, None, 200).unwrap();
    }
    let rows: i64 = db
        .query_row("SELECT COUNT(*) FROM audit_v1", [], |r| r.get(0))
        .unwrap();
    assert!(rows <= AUDIT_KEEP + 256, "{rows}");
}

#[test]
fn quota_files_are_validated() {
    assert!(QuotaConfig::parse(br#"{"shares":{"nothex":1}}"#).is_err());
    assert!(QuotaConfig::parse(br#"{"default":1,"extra":2}"#).is_err());
    assert!(QuotaConfig::parse(br#"{"default":18446744073709551615}"#).is_err());
    assert_eq!(QuotaConfig::parse(b"{}").unwrap(), QuotaConfig::default());
}

#[test]
fn routes_are_classified_with_bounded_labels() {
    fn name(p: &str) -> (&'static str, Option<String>) {
        let (route, share) = metrics::classify(p);
        (metrics::ROUTES[route], share.map(str::to_owned))
    }
    let a = Some(A.to_owned());
    assert_eq!(name(&format!("/v1/shares/{A}/ops/{B}")), ("ops", a.clone()));
    assert_eq!(
        name(&format!("/v1/shares/{A}/live/r/presence/p")),
        ("presence", a.clone())
    );
    assert_eq!(
        name(&format!("/v1/shares/{A}/live/r/retire")),
        ("retire", a)
    );
    assert_eq!(name("/v1/shares/NOT-A-SHARE/next/start"), ("next", None));
    assert_eq!(name("/app/api"), ("console", None));
    assert_eq!(name("/ops/v1/audit"), ("monitor", None));
    assert_eq!(name("/../../etc"), ("other", None));
}

#[test]
fn denials_never_evict_other_audit_events() {
    let db = database();
    audit(&db, "console.revoke", Some("admin"), Some(A), 200).unwrap();
    db.execute(
        "INSERT INTO members_v1(share,id,label,role,expires,wrapped) VALUES(?1,'m','l','viewer',0,'w')",
        [A],
    )
    .unwrap();
    for status in [401, 403, 429] {
        for _ in 0..(DENIALS_KEEP + 300) / 3 {
            audit(&db, "http.ops.put", Some("stranger"), Some(A), status).unwrap();
        }
    }
    let count = |table: &str| -> i64 {
        db.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
            .unwrap()
    };
    assert_eq!(
        count("audit_v1"),
        2,
        "authenticated events survive the flood"
    );
    assert!(count("audit_denials_v1") <= DENIALS_KEEP + 256);
    // Readers see both logs merged, newest first, with the same row shape.
    let rows = recent_audit(&db, AUDIT_MAX, Some(A)).unwrap();
    let actions: std::collections::BTreeSet<&str> =
        rows.iter().map(|r| r["action"].as_str().unwrap()).collect();
    assert!(actions.contains("http.ops.put"));
    let all = recent_audit(&db, DENIALS_KEEP * 2, Some(A)).unwrap();
    assert!(all.iter().any(|r| r["action"] == "console.revoke"));
    assert!(all.iter().any(|r| r["action"] == "member.add"));
    assert_eq!(
        storage(&db).unwrap().audit_rows,
        count("audit_v1") + count("audit_denials_v1")
    );
}

#[test]
fn denial_audit_queue_is_bounded() {
    let held: Vec<_> = std::iter::from_fn(enqueue).take(AUDIT_QUEUE + 5).collect();
    assert_eq!(held.len(), AUDIT_QUEUE);
    assert!(enqueue().is_none());
    drop(held);
    assert!(enqueue().is_some());
}

#[tokio::test]
async fn cancelling_a_pending_request_releases_the_gauge() {
    use axum::body::Body;
    use tower::ServiceExt;

    let app = Router::new()
        .route("/", get(std::future::pending::<StatusCode>))
        .layer(axum::middleware::from_fn(observe));
    let before = metrics::IN_FLIGHT.load(Relaxed);
    let mut request = Box::pin(app.oneshot(Request::new(Body::empty())));
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    assert!(request.as_mut().poll(&mut cx).is_pending());
    assert_eq!(metrics::IN_FLIGHT.load(Relaxed), before + 1);
    drop(request);
    assert_eq!(metrics::IN_FLIGHT.load(Relaxed), before);
}
