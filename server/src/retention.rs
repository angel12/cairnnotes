//! Retention: plan, review, back up, then remove exactly what was reviewed.
//!
//! The planner only proposes data that no client can still need:
//!
//! - invitations that expired unclaimed (they never received folder keys);
//! - live rooms an editor retired after publishing their text, untouched since;
//! - optionally, live rooms written under an earlier key generation (unreachable,
//!   but possibly holding unpublished edits, so off by default);
//! - snapshot history before a registered checkpoint, once every device of the
//!   share follows the retention contract and has synced past the checkpoint.
//!
//! `apply` refuses unless the recomputed plan matches the reviewed digest, takes and
//! verifies a backup, checks every item is in that backup, and deletes in one
//! transaction. See `docs/server-admin.md` and `docs/retention-contract.md`.
use crate::{
    admin::{Format, Mode, check_share, format_bytes, format_time, now, open_read_only},
    backup::{self, hex},
};
use anyhow::{Context, Result, bail, ensure};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
};

const DAY: i64 = 86_400;

/// Removal after a number of days, with a lower bound enforced at load time.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rule {
    pub after_days: u32,
}

/// Snapshot-history pruning to registered checkpoints.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HistoryRule {
    /// A checkpoint must be this old before history before it is removed.
    pub keep_days: u32,
    /// Every device must have advertised the retention contract within this window.
    pub capability_window_days: u32,
}

/// A retention policy. `null` disables a category; a missing key uses its default.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Policy {
    pub expired_invitations: Option<Rule>,
    pub retired_live_rooms: Option<Rule>,
    pub unreachable_live_rooms: Option<Rule>,
    pub snapshot_history: Option<HistoryRule>,
}

impl Default for Policy {
    fn default() -> Self {
        Self {
            expired_invitations: Some(Rule { after_days: 7 }),
            retired_live_rooms: Some(Rule { after_days: 30 }),
            unreachable_live_rooms: None,
            snapshot_history: Some(HistoryRule {
                keep_days: 90,
                capability_window_days: 30,
            }),
        }
    }
}

impl Policy {
    /// Lower bounds that protect against a typo deleting fresh data.
    const MIN_RETIRED_DAYS: u32 = 7;
    const MIN_UNREACHABLE_DAYS: u32 = 30;
    const MIN_HISTORY_DAYS: u32 = 7;

    /// Loads and validates a policy file, or the defaults when `path` is `None`.
    ///
    /// # Errors
    /// Fails on unreadable or unknown fields and on values below the safety floors.
    pub fn load(path: Option<&Path>) -> Result<Self> {
        let policy: Self = match path {
            None => Self::default(),
            Some(path) => serde_json::from_slice(
                &std::fs::read(path).with_context(|| format!("reading {}", path.display()))?,
            )
            .with_context(|| format!("parsing policy {}", path.display()))?,
        };
        policy.validate()?;
        Ok(policy)
    }

    pub(crate) fn validate(&self) -> Result<()> {
        if let Some(rule) = self.retired_live_rooms {
            ensure!(
                rule.after_days >= Self::MIN_RETIRED_DAYS,
                "retired_live_rooms.after_days must be at least {}",
                Self::MIN_RETIRED_DAYS
            );
        }
        if let Some(rule) = self.unreachable_live_rooms {
            ensure!(
                rule.after_days >= Self::MIN_UNREACHABLE_DAYS,
                "unreachable_live_rooms.after_days must be at least {}",
                Self::MIN_UNREACHABLE_DAYS
            );
        }
        if let Some(rule) = self.snapshot_history {
            ensure!(
                rule.keep_days >= Self::MIN_HISTORY_DAYS,
                "snapshot_history.keep_days must be at least {}",
                Self::MIN_HISTORY_DAYS
            );
            ensure!(
                (1..=365).contains(&rule.capability_window_days),
                "snapshot_history.capability_window_days must be 1 to 365"
            );
        }
        Ok(())
    }
}

/// What an item removes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Kind {
    ExpiredInvitation,
    RetiredLiveRoom,
    UnreachableLiveRoom,
    SnapshotHistory,
}

/// One removal. `target` is a member ID, a room ID or a checkpoint's base operation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Item {
    pub kind: Kind,
    pub share: String,
    pub target: String,
    pub detail: String,
    pub bytes: i64,
    /// Digest of exactly the rows that will be deleted.
    pub fingerprint: String,
}

/// A category that cannot run for a share, and why.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Blocked {
    pub kind: Kind,
    pub share: String,
    pub reason: String,
}

/// The reviewed unit of work.
#[derive(Debug, Clone, Serialize)]
pub struct Plan {
    pub generated_at: i64,
    pub policy: Policy,
    pub items: Vec<Item>,
    pub blocked: Vec<Blocked>,
    /// Commits to the policy and every item, including fingerprints.
    pub digest: String,
}

impl Plan {
    fn new(policy: &Policy, mut items: Vec<Item>, blocked: Vec<Blocked>, at: i64) -> Self {
        items.sort_by(|a, b| (a.kind, &a.share, &a.target).cmp(&(b.kind, &b.share, &b.target)));
        let digest = {
            let committed =
                serde_json::to_vec(&(policy, &items)).expect("plan items serialize to JSON");
            hex(&Sha256::digest(committed))[..16].to_owned()
        };
        Self {
            generated_at: at,
            policy: policy.clone(),
            items,
            blocked,
            digest,
        }
    }

    pub fn bytes(&self) -> i64 {
        self.items.iter().map(|i| i.bytes).sum()
    }
}

/// Builds the plan from the database's current state. Changes nothing.
///
/// # Errors
/// Fails on SQLite errors or invalid grants (fail closed: no grants, no plan).
pub fn plan(db: &Connection, grants: &Path, policy: &Policy, at: i64) -> Result<Plan> {
    let grants = read_grants(grants)?;
    let tx = db.unchecked_transaction()?;
    let plan = build(&tx, &grants, policy, at)?;
    tx.finish()?;
    Ok(plan)
}

fn read_grants(path: &Path) -> Result<Vec<crate::Grant>> {
    crate::load_grants(path)
        .map_err(|err| anyhow::anyhow!("{err}"))
        .with_context(|| format!("reading grants {}", path.display()))
}

fn build(db: &Connection, grants: &[crate::Grant], policy: &Policy, at: i64) -> Result<Plan> {
    let mut items = Vec::new();
    let mut blocked = Vec::new();
    if let Some(rule) = policy.expired_invitations {
        expired_invitations(db, at - i64::from(rule.after_days) * DAY, &mut items)?;
    }
    if let Some(rule) = policy.retired_live_rooms {
        retired_rooms(db, at - i64::from(rule.after_days) * DAY, &mut items)?;
    }
    if let Some(rule) = policy.unreachable_live_rooms {
        unreachable_rooms(db, at - i64::from(rule.after_days) * DAY, &mut items)?;
    }
    if let Some(rule) = policy.snapshot_history {
        snapshot_history(db, grants, rule, at, &mut items, &mut blocked)?;
    }
    Ok(Plan::new(policy, items, blocked, at))
}

fn expired_invitations(db: &Connection, cutoff: i64, items: &mut Vec<Item>) -> Result<()> {
    let mut stmt = db.prepare(
        "SELECT share,id,expires FROM members_v1
         WHERE device IS NULL AND expires<=?1 ORDER BY share,id",
    )?;
    let rows = stmt
        .query_map([cutoff], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get(2)?))
        })?
        .collect::<rusqlite::Result<Vec<(String, String, i64)>>>()?;
    for (share, id, expires) in rows {
        items.push(Item {
            kind: Kind::ExpiredInvitation,
            fingerprint: member_fingerprint(db, &share, &id)?
                .context("invitation vanished while planning")?,
            detail: format!("unclaimed, expired {}", format_time(Some(expires))),
            bytes: 0,
            share,
            target: id,
        });
    }
    Ok(())
}

fn member_fingerprint(db: &Connection, share: &str, id: &str) -> Result<Option<String>> {
    Ok(db
        .query_row(
            "SELECT label,role,ticket,expires,device,wrapped FROM members_v1
             WHERE share=?1 AND id=?2 AND device IS NULL",
            params![share, id],
            |r| {
                let fields = (
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Option<String>>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, Option<String>>(4)?,
                    r.get::<_, String>(5)?,
                );
                Ok(hex(&Sha256::digest(
                    serde_json::to_vec(&fields).expect("member row serializes"),
                )))
            },
        )
        .optional()?)
}

fn operation_count(count: i64) -> String {
    format!("{count} op{}", if count == 1 { "" } else { "s" })
}

fn retired_rooms(db: &Connection, cutoff: i64, items: &mut Vec<Item>) -> Result<()> {
    let mut stmt = db.prepare(
        "SELECT r.share,r.room,COUNT(*),r.retired_at,SUM(length(l.data))
         FROM live_rooms_v1 r JOIN live_ops_v1 l ON l.share=r.share AND l.room=r.room
         WHERE r.retired_head IS NOT NULL AND r.retired_at<=?1
         GROUP BY r.share,r.room
         HAVING r.retired_head=MAX(l.seq)
         ORDER BY r.share,r.room",
    )?;
    let rows = stmt
        .query_map([cutoff], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, i64>(4)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for (share, room, count, retired_at, bytes) in rows {
        let summary = backup::room_summary(db, &share, &room)?;
        items.push(Item {
            kind: Kind::RetiredLiveRoom,
            detail: format!(
                "{}, retired {}",
                operation_count(count),
                format_time(Some(retired_at))
            ),
            fingerprint: summary.chain,
            bytes,
            share,
            target: room,
        });
    }
    Ok(())
}

fn unreachable_rooms(db: &Connection, cutoff: i64, items: &mut Vec<Item>) -> Result<()> {
    let mut stmt = db.prepare(
        "SELECT r.share,r.room,r.epoch,g.epoch,r.updated,SUM(length(l.data)),COUNT(*)
         FROM live_rooms_v1 r JOIN groups_v1 g ON g.share=r.share
         JOIN live_ops_v1 l ON l.share=r.share AND l.room=r.room
         WHERE r.epoch IS NOT NULL AND r.epoch<g.epoch AND r.updated<=?1
           AND r.retired_head IS NULL
         GROUP BY r.share,r.room
         ORDER BY r.share,r.room",
    )?;
    let rows = stmt
        .query_map([cutoff], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, i64>(4)?,
                r.get::<_, i64>(5)?,
                r.get::<_, i64>(6)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for (share, room, epoch, current, updated, bytes, count) in rows {
        let summary = backup::room_summary(db, &share, &room)?;
        items.push(Item {
            kind: Kind::UnreachableLiveRoom,
            detail: format!(
                "{}, key generation {epoch} of {current}, last edit {}; \
                 may hold edits never published to a snapshot",
                operation_count(count),
                format_time(Some(updated))
            ),
            fingerprint: summary.chain,
            bytes,
            share,
            target: room,
        });
    }
    Ok(())
}

/// A registered checkpoint with the sequences of its base and snapshot operations.
struct Checkpoint {
    base: String,
    base_seq: i64,
    snapshot_seq: i64,
    created: i64,
}

fn snapshot_history(
    db: &Connection,
    grants: &[crate::Grant],
    rule: HistoryRule,
    at: i64,
    items: &mut Vec<Item>,
    blocked: &mut Vec<Blocked>,
) -> Result<()> {
    let shares: Vec<(String, i64)> = db
        .prepare("SELECT share,MIN(seq) FROM ops GROUP BY share ORDER BY share")?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    for (share, first) in shares {
        let mut block = |reason: String| {
            blocked.push(Blocked {
                kind: Kind::SnapshotHistory,
                share: share.clone(),
                reason,
            });
        };
        let checkpoints: Vec<Checkpoint> = db
            .prepare(
                "SELECT c.base,b.seq,s.seq,c.created FROM checkpoints_v1 c
                 JOIN ops b ON b.share=c.share AND b.id=c.base
                 JOIN ops s ON s.share=c.share AND s.id=c.snapshot
                 WHERE c.share=?1 AND b.seq<s.seq ORDER BY s.seq DESC",
            )?
            .query_map([&share], |r| {
                Ok(Checkpoint {
                    base: r.get(0)?,
                    base_seq: r.get(1)?,
                    snapshot_seq: r.get(2)?,
                    created: r.get(3)?,
                })
            })?
            .collect::<rusqlite::Result<_>>()?;
        if checkpoints.is_empty() {
            block(
                "no registered checkpoint (clients must publish one; see the retention contract)"
                    .to_owned(),
            );
            continue;
        }
        let Some(checkpoint) = checkpoints
            .iter()
            .find(|c| c.created <= at - i64::from(rule.keep_days) * DAY)
        else {
            block(format!(
                "newest checkpoint is younger than keep_days ({})",
                rule.keep_days
            ));
            continue;
        };
        if checkpoint.base_seq <= first {
            block("history before the newest eligible checkpoint is already pruned".to_owned());
            continue;
        }
        if let Some(reason) = devices_block(db, grants, &share, checkpoint, rule, at)? {
            block(reason);
            continue;
        }
        let (ops, bytes, chain) = prefix(db, &share, checkpoint.base_seq)?;
        items.push(Item {
            kind: Kind::SnapshotHistory,
            detail: format!(
                "{ops} operations before sequence {} (checkpoint registered {})",
                checkpoint.base_seq,
                format_time(Some(checkpoint.created))
            ),
            bytes,
            fingerprint: chain,
            share: share.clone(),
            target: checkpoint.base.clone(),
        });
    }
    Ok(())
}

/// Why the devices of `share` still need history before `checkpoint`, if they do.
fn devices_block(
    db: &Connection,
    grants: &[crate::Grant],
    share: &str,
    checkpoint: &Checkpoint,
    rule: HistoryRule,
    at: i64,
) -> Result<Option<String>> {
    let mut credentials: BTreeSet<String> = grants
        .iter()
        .filter(|g| g.share == share)
        .map(|g| {
            if g.owner {
                crate::web::effective(db, share, &g.token_hash)
            } else {
                Ok(g.token_hash.clone())
            }
        })
        .collect::<rusqlite::Result<_>>()?;
    if credentials.is_empty() {
        return Ok(Some(
            "share has no grant; use `admin purge-share` instead".to_owned(),
        ));
    }
    let mut unused = 0;
    for grant in grants
        .iter()
        .filter(|g| g.share == share && crate::pairing::can_pair(g))
    {
        for child in crate::pairing::children(db, share, &grant.token_hash, at)? {
            if child.expires.is_some() {
                unused += 1;
            } else {
                credentials.insert(child.device);
            }
        }
    }
    if unused > 0 {
        return Ok(Some(format!(
            "{unused} unused pairing codes: the receiving devices' app versions are unknown \
             (they expire within {} hours, or revoke them)",
            crate::pairing::PENDING_SECONDS / 3600
        )));
    }
    let pending: i64 = db.query_row(
        "SELECT COUNT(*) FROM members_v1 WHERE share=?1 AND device IS NULL AND expires>?2",
        params![share, at],
        |r| r.get(0),
    )?;
    if pending > 0 {
        return Ok(Some(format!(
            "{pending} unclaimed invitations: the recipients' app versions are unknown"
        )));
    }
    let mut stmt =
        db.prepare("SELECT device FROM members_v1 WHERE share=?1 AND device IS NOT NULL")?;
    for device in stmt.query_map([share], |r| r.get::<_, String>(0))? {
        credentials.insert(device?);
    }
    let window = at - i64::from(rule.capability_window_days) * DAY;
    let mut lagging = 0;
    let mut legacy = 0;
    for credential in &credentials {
        let row: Option<(Option<i64>, i64)> = db
            .query_row(
                "SELECT capable_at,cursor FROM access_v1 WHERE share=?1 AND credential=?2",
                params![share, credential],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match row {
            Some((Some(capable), cursor)) if capable >= window => {
                if cursor < checkpoint.snapshot_seq {
                    lagging += 1;
                }
            }
            _ => legacy += 1,
        }
    }
    Ok(match (legacy, lagging) {
        (0, 0) => None,
        (0, n) => Some(format!(
            "{n} of {} devices have not synced through the checkpoint",
            credentials.len()
        )),
        (n, _) => Some(format!(
            "{n} of {} devices have not advertised the retention contract within {} days \
             (update the app or revoke unused devices)",
            credentials.len(),
            rule.capability_window_days
        )),
    })
}

/// Count, payload bytes and hash chain of a share's operations below `below`.
fn prefix(db: &Connection, share: &str, below: i64) -> Result<(i64, i64, String)> {
    let mut stmt = db
        .prepare_cached("SELECT seq,id,envelope FROM ops WHERE share=?1 AND seq<?2 ORDER BY seq")?;
    let mut rows = stmt.query(params![share, below])?;
    let (mut ops, mut bytes) = (0, 0);
    let mut hasher = Sha256::new();
    while let Some(row) = rows.next()? {
        let seq: i64 = row.get(0)?;
        let id: String = row.get(1)?;
        let data = row.get_ref(2)?.as_blob()?;
        ops += 1;
        bytes += i64::try_from(data.len()).expect("envelope length fits in i64");
        hasher.update(seq.to_be_bytes());
        hasher.update(id.as_bytes());
        hasher.update(Sha256::digest(data));
    }
    Ok((ops, bytes, hex(&hasher.finalize())))
}

/// Recomputes an item's fingerprint in `db`, or `None` if its rows are absent.
fn fingerprint(db: &Connection, item: &Item) -> Result<Option<String>> {
    Ok(match item.kind {
        Kind::ExpiredInvitation => member_fingerprint(db, &item.share, &item.target)?,
        Kind::RetiredLiveRoom | Kind::UnreachableLiveRoom => {
            let summary = backup::room_summary(db, &item.share, &item.target)?;
            (summary.head > 0).then_some(summary.chain)
        }
        Kind::SnapshotHistory => {
            let base: Option<i64> = db
                .query_row(
                    "SELECT seq FROM ops WHERE share=?1 AND id=?2",
                    params![item.share, item.target],
                    |r| r.get(0),
                )
                .optional()?;
            match base {
                Some(base) => Some(prefix(db, &item.share, base)?.2),
                None => None,
            }
        }
    })
}

/// Prints the plan for review.
///
/// # Errors
/// Fails only if JSON serialization fails.
pub fn print(plan: &Plan, format: Format) -> Result<()> {
    if format == Format::Json {
        println!("{}", serde_json::to_string_pretty(plan)?);
        return Ok(());
    }
    println!("Retention plan (dry run, nothing changed)");
    if plan.items.is_empty() {
        println!("  Nothing is eligible for removal.");
    }
    for item in &plan.items {
        println!(
            "  remove {:<22} share {} {} — {} ({})",
            label(item.kind),
            item.share,
            item.target,
            item.detail,
            format_bytes(u64::try_from(item.bytes).unwrap_or(0))
        );
    }
    for blocked in &plan.blocked {
        println!(
            "  keep   {:<22} share {} — {}",
            label(blocked.kind),
            blocked.share,
            blocked.reason
        );
    }
    if !plan.items.is_empty() {
        println!(
            "{} items, {} of payload. To apply exactly this plan:\n  \
             cairn-server admin retention apply --db … --grants … [--policy …] \
             --backup-dir DIR --plan {}",
            plan.items.len(),
            format_bytes(u64::try_from(plan.bytes()).unwrap_or(0)),
            plan.digest
        );
    }
    Ok(())
}

fn label(kind: Kind) -> &'static str {
    match kind {
        Kind::ExpiredInvitation => "expired-invitation",
        Kind::RetiredLiveRoom => "retired-live-room",
        Kind::UnreachableLiveRoom => "unreachable-live-room",
        Kind::SnapshotHistory => "snapshot-history",
    }
}

/// Applies a reviewed plan.
///
/// # Errors
/// Refuses, deleting nothing, when the plan changed since review, the backup cannot
/// be made or verified, or any item is missing from the backup.
pub fn apply(
    db: &mut Connection,
    db_path: &Path,
    grants_path: &Path,
    policy: &Policy,
    reviewed: &str,
    backup_dir: &Path,
) -> Result<()> {
    let first = plan(db, grants_path, policy, now())?;
    ensure!(
        first.digest == reviewed,
        "the plan changed since review (now {}); run `retention plan` again",
        first.digest
    );
    if first.items.is_empty() {
        println!("Nothing to remove.");
        return Ok(());
    }
    let copy_path = backup::create_pinned(
        db_path,
        Some(grants_path),
        backup_dir,
        &format!("retention apply {reviewed}"),
    )?;
    println!("Verified backup: {}", copy_path.display());
    let copy = open_read_only(&copy_path)?;
    let grants = read_grants(grants_path)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let current = build(&tx, &grants, policy, now())?;
    ensure!(
        current.digest == reviewed,
        "the data changed while backing up; nothing was removed. Run `retention plan` again"
    );
    for item in &current.items {
        ensure!(
            fingerprint(&copy, item)?.as_deref() == Some(item.fingerprint.as_str()),
            "{} {} of share {} is not identical in the backup; nothing was removed",
            label(item.kind),
            item.target,
            item.share
        );
    }
    let mut bumped = BTreeSet::new();
    for item in &current.items {
        remove(&tx, item, &mut bumped)?;
    }
    tx.commit()?;
    println!(
        "Removed {} items ({} of payload). Free pages are reused; run `admin compact` to shrink the file.",
        current.items.len(),
        format_bytes(u64::try_from(current.bytes()).unwrap_or(0))
    );
    Ok(())
}

fn remove(tx: &Connection, item: &Item, bumped: &mut BTreeSet<String>) -> Result<()> {
    let (share, target) = (&item.share, &item.target);
    match item.kind {
        Kind::ExpiredInvitation => {
            let removed = tx.execute(
                "DELETE FROM members_v1 WHERE share=?1 AND id=?2 AND device IS NULL",
                params![share, target],
            )?;
            ensure!(removed == 1, "invitation {target} changed during removal");
            // Owners holding the old roster version must refresh before changing it.
            if bumped.insert(share.clone()) {
                tx.execute(
                    "UPDATE groups_v1 SET version=version+1 WHERE share=?1",
                    [share],
                )?;
            }
        }
        Kind::RetiredLiveRoom | Kind::UnreachableLiveRoom => {
            tx.execute(
                "DELETE FROM live_ops_v1 WHERE share=?1 AND room=?2",
                params![share, target],
            )?;
            tx.execute(
                "DELETE FROM live_rooms_v1 WHERE share=?1 AND room=?2",
                params![share, target],
            )?;
            tx.execute(
                "INSERT OR REPLACE INTO live_tombstones_v1(share,room,pruned_at)
                 VALUES(?1,?2,unixepoch())",
                params![share, target],
            )?;
        }
        Kind::SnapshotHistory => {
            let base: i64 = tx.query_row(
                "SELECT seq FROM ops WHERE share=?1 AND id=?2",
                params![share, target],
                |r| r.get(0),
            )?;
            tx.execute(
                "DELETE FROM ops WHERE share=?1 AND seq<?2",
                params![share, base],
            )?;
            tx.execute(
                "DELETE FROM op_times_v1 WHERE share=?1 AND seq<?2",
                params![share, base],
            )?;
            tx.execute(
                "DELETE FROM checkpoints_v1 WHERE share=?1 AND NOT EXISTS
                   (SELECT 1 FROM ops WHERE ops.share=?1 AND ops.id=checkpoints_v1.base)",
                [share],
            )?;
        }
    }
    Ok(())
}

/// Options for [`purge_share`].
#[derive(Debug, Clone)]
pub struct Purge {
    pub share: String,
    pub confirm: Option<String>,
    pub min_idle_days: u32,
    pub backup_dir: Option<PathBuf>,
    pub mode: Mode,
}

/// Every table that stores per-share data, in deletion order.
const SHARE_TABLES: [&str; 15] = [
    "ops",
    "op_times_v1",
    "checkpoints_v1",
    "live_ops_v1",
    "live_rooms_v1",
    "live_tombstones_v1",
    "members_v1",
    "groups_v1",
    "access_v1",
    "console_names",
    "console_owners",
    "console_envelopes",
    "console_devices",
    "private_pairings",
    "identity_links_v1",
];

/// Removes every row of a share that no grant names. Dry run unless `mode` is apply.
///
/// # Errors
/// Refuses while a grant names the share, when it was active within
/// `min_idle_days`, without a matching `--confirm`, or when the backup fails.
pub fn purge_share(
    db: &mut Connection,
    db_path: &Path,
    grants_path: &Path,
    options: &Purge,
) -> Result<()> {
    let share = options.share.as_str();
    check_share(share)?;
    let idle_since = now() - i64::from(options.min_idle_days) * DAY;
    // Row counts per table, and why applying would be refused, if it would.
    type Check = (BTreeMap<&'static str, i64>, Option<String>);
    let check = |db: &Connection| -> Result<Check> {
        let mut refusal = None;
        if read_grants(grants_path)?.iter().any(|g| g.share == share) {
            refusal = Some(format!(
                "a grant still names share {share}; revoke it before purging"
            ));
        }
        let last: Option<i64> = db.query_row(
            "SELECT MAX(t) FROM (
               SELECT MAX(at) t FROM op_times_v1 WHERE share=?1
               UNION ALL SELECT MAX(updated) FROM live_rooms_v1 WHERE share=?1
               UNION ALL SELECT MAX(last_seen) FROM access_v1 WHERE share=?1
               UNION ALL SELECT MAX(created) FROM checkpoints_v1 WHERE share=?1)",
            [share],
            |r| r.get(0),
        )?;
        if refusal.is_none() && last.is_some_and(|last| last > idle_since) {
            refusal = Some(format!(
                "share {share} was active at {}, within {} days; lower --min-idle-days to override",
                format_time(last),
                options.min_idle_days
            ));
        }
        let counts = SHARE_TABLES
            .iter()
            .map(|table| {
                let count: i64 = db.query_row(
                    &format!("SELECT COUNT(*) FROM {table} WHERE share=?1"),
                    [share],
                    |r| r.get(0),
                )?;
                Ok((*table, count))
            })
            .collect::<Result<_>>()?;
        Ok((counts, refusal))
    };
    let (counts, refusal) = check(db)?;
    let bytes: i64 = db.query_row(
        "SELECT (SELECT COALESCE(SUM(length(envelope)),0) FROM ops WHERE share=?1)
              + (SELECT COALESCE(SUM(length(data)),0) FROM live_ops_v1 WHERE share=?1)",
        [share],
        |r| r.get(0),
    )?;
    let rows: i64 = counts.values().sum();
    println!(
        "Share {share}: {rows} rows, {} of payload ({})",
        format_bytes(u64::try_from(bytes).unwrap_or(0)),
        counts
            .iter()
            .filter(|(_, n)| **n > 0)
            .map(|(t, n)| format!("{t} {n}"))
            .collect::<Vec<_>>()
            .join(", ")
    );
    if rows == 0 {
        println!("Nothing stored for this share.");
        return Ok(());
    }
    if options.mode == Mode::DryRun {
        match &refusal {
            Some(reason) => {
                println!("Dry run: nothing removed. Applying would be refused: {reason}")
            }
            None => println!(
                "Dry run: nothing removed. Add --confirm {share} --backup-dir DIR --apply to purge."
            ),
        }
        return Ok(());
    }
    if let Some(reason) = refusal {
        bail!(reason);
    }
    ensure!(
        options.confirm.as_deref() == Some(share),
        "repeat the share ID with --confirm to purge it"
    );
    let backup_dir = options
        .backup_dir
        .as_deref()
        .context("--backup-dir is required to purge")?;
    let copy_path = backup::create_pinned(
        db_path,
        Some(grants_path),
        backup_dir,
        &format!("purge-share {share}"),
    )?;
    println!("Verified backup: {}", copy_path.display());
    let copy = open_read_only(&copy_path)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    ensure!(
        check(&tx)? == (counts, None),
        "the share or its grants changed while backing up; nothing was removed"
    );
    ensure!(
        share_fingerprint(&tx, share)? == share_fingerprint(&copy, share)?,
        "the backup does not hold this share's data; nothing was removed"
    );
    for table in SHARE_TABLES {
        tx.execute(&format!("DELETE FROM {table} WHERE share=?1"), [share])?;
    }
    tx.commit()?;
    println!("Purged share {share}. Run `admin compact` to shrink the file.");
    Ok(())
}

/// Hash of a share's operations and live rooms, for comparing a source and a backup.
fn share_fingerprint(db: &Connection, share: &str) -> Result<String> {
    let (_, _, log) = prefix(db, share, i64::MAX)?;
    let mut hasher = Sha256::new();
    hasher.update(log.as_bytes());
    let rooms: Vec<String> = db
        .prepare("SELECT DISTINCT room FROM live_ops_v1 WHERE share=?1 ORDER BY room")?
        .query_map([share], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for room in rooms {
        hasher.update(room.as_bytes());
        hasher.update(backup::room_summary(db, share, &room)?.chain.as_bytes());
    }
    let members: i64 = db.query_row(
        "SELECT COUNT(*) FROM members_v1 WHERE share=?1",
        [share],
        |r| r.get(0),
    )?;
    hasher.update(members.to_be_bytes());
    Ok(hex(&hasher.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn policy_defaults_disable_unreachable_rooms_and_enforce_floors() -> Result<()> {
        let policy: Policy = serde_json::from_str("{}")?;
        assert_eq!(policy, Policy::default());
        assert_eq!(policy.unreachable_live_rooms, None);
        let off: Policy = serde_json::from_str(r#"{"expired_invitations":null}"#)?;
        assert_eq!(off.expired_invitations, None);
        let low: Policy = serde_json::from_str(r#"{"unreachable_live_rooms":{"after_days":1}}"#)?;
        assert!(low.validate().is_err());
        assert!(serde_json::from_str::<Policy>(r#"{"typo":1}"#).is_err());
        Ok(())
    }

    #[test]
    fn compacted_rooms_count_stored_operations_in_the_plan() -> Result<()> {
        let db = crate::tests::database();
        db.execute_batch(
            "INSERT INTO live_ops_v1(share,room,seq,id,data) VALUES
               ('s','retired',128,'a',X'01'), ('s','stale',128,'b',X'02'),
               ('s','stale',129,'c',X'03');
             UPDATE live_rooms_v1 SET updated=1;
             UPDATE live_rooms_v1 SET retired_head=128,retired_at=1 WHERE room='retired';
             INSERT INTO groups_v1 VALUES('s',1,1);",
        )?;
        let policy = Policy {
            unreachable_live_rooms: Some(Rule { after_days: 30 }),
            ..Policy::default()
        };
        let plan = build(&db, &[], &policy, 31 * DAY)?;
        assert_eq!(plan.items.len(), 2);
        for (room, expected) in [("retired", "1 op"), ("stale", "2 ops")] {
            let item = plan.items.iter().find(|item| item.target == room).unwrap();
            assert_eq!(item.detail.split(',').next(), Some(expected), "{room}");
        }
        Ok(())
    }

    #[test]
    fn digest_commits_to_items() {
        let policy = Policy::default();
        let item = Item {
            kind: Kind::RetiredLiveRoom,
            share: "s".into(),
            target: "r".into(),
            detail: String::new(),
            bytes: 1,
            fingerprint: "a".into(),
        };
        let one = Plan::new(&policy, vec![item.clone()], Vec::new(), 0);
        let changed = Item {
            fingerprint: "b".into(),
            ..item
        };
        let two = Plan::new(&policy, vec![changed], Vec::new(), 5);
        assert_ne!(one.digest, two.digest);
        assert_eq!(
            one.digest,
            Plan::new(&policy, one.items.clone(), Vec::new(), 9).digest,
            "time of planning is not part of the digest"
        );
    }
}
