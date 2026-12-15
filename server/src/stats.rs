//! Storage accounting per share: snapshot log, live rooms, membership and activity.
use crate::admin::{Format, format_bytes, format_time, now};
use anyhow::{Context, Result};
use rusqlite::{Connection, params};
use serde::Serialize;
use std::{collections::BTreeMap, path::Path};

/// How a share is reachable according to the current grants.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum ShareKind {
    /// Device grants without an owner: a private vault share.
    Private,
    /// An owner grant with app-managed members.
    Folder,
    /// No grant names this share; no client can reach its data.
    #[default]
    Ungranted,
}

/// Storage and activity of one share. Times are Unix seconds; `None` is unknown.
#[derive(Debug, Clone, Default, Serialize)]
pub struct ShareStats {
    pub share: String,
    pub kind: ShareKind,
    pub grants: usize,
    pub epoch: i64,
    pub members: i64,
    pub pending_invitations: i64,
    pub expired_invitations: i64,
    pub ops: i64,
    pub op_bytes: i64,
    pub first_seq: Option<i64>,
    pub head: i64,
    /// Operations appended before this server version tracked times.
    pub untimed_ops: i64,
    pub first_op_at: Option<i64>,
    pub last_op_at: Option<i64>,
    pub checkpoints: i64,
    pub rooms: i64,
    pub live_ops: i64,
    pub live_bytes: i64,
    pub last_live_at: Option<i64>,
    pub retired_rooms: i64,
    /// Rooms written under an earlier key generation. No client can open them.
    pub stale_generation_rooms: i64,
    /// Rooms whose generation is unknown because they predate tracking.
    pub unknown_generation_rooms: i64,
    pub pruned_rooms: i64,
    pub last_seen: Option<i64>,
}

impl ShareStats {
    /// Bytes of stored payloads (snapshot log plus live rooms), excluding SQLite overhead.
    pub fn payload_bytes(&self) -> i64 {
        self.op_bytes + self.live_bytes
    }

    /// Latest known activity of any kind.
    pub fn last_activity(&self) -> Option<i64> {
        [self.last_op_at, self.last_live_at, self.last_seen]
            .into_iter()
            .flatten()
            .max()
    }
}

/// The database file as a whole.
#[derive(Debug, Clone, Serialize)]
pub struct DatabaseStats {
    pub path: String,
    pub file_bytes: u64,
    pub journal_bytes: u64,
    pub page_size: i64,
    pub pages: i64,
    pub free_pages: i64,
}

/// Everything `admin stats` reports.
#[derive(Debug, Clone, Serialize)]
pub struct Report {
    pub generated_at: i64,
    pub database: DatabaseStats,
    pub shares: Vec<ShareStats>,
}

/// Collects storage statistics. Read-only apart from the schema migration in `open`.
///
/// # Errors
/// Fails on SQLite errors or when the grants file is missing or invalid, because a
/// report that silently treats every share as ungranted would invite wrong cleanup.
pub fn collect(db: &Connection, path: &Path, grants: &Path) -> Result<Report> {
    let grants = crate::load_grants(grants)
        .map_err(|err| anyhow::anyhow!("{err}"))
        .with_context(|| format!("reading {}", grants.display()))?;
    let mut shares: BTreeMap<String, ShareStats> = BTreeMap::new();
    for grant in &grants {
        let stats = slot(&mut shares, &grant.share);
        stats.grants += 1;
        stats.kind = if grant.owner || stats.kind == ShareKind::Folder {
            ShareKind::Folder
        } else {
            ShareKind::Private
        };
    }
    let tx = db.unchecked_transaction()?;
    let now = now();
    // Every query yields the share first; `apply` copies the remaining columns.
    let mut each =
        |sql: &str,
         apply: &mut dyn FnMut(&mut ShareStats, &rusqlite::Row<'_>) -> rusqlite::Result<()>|
         -> Result<()> {
            let mut stmt = tx.prepare(sql)?;
            let mut rows = if stmt.parameter_count() == 1 {
                stmt.query(params![now])?
            } else {
                stmt.query([])?
            };
            while let Some(row) = rows.next()? {
                let share: String = row.get(0)?;
                apply(slot(&mut shares, &share), row)?;
            }
            Ok(())
        };
    each(
        "SELECT share,COUNT(*),COALESCE(SUM(length(envelope)),0),MIN(seq),MAX(seq)
         FROM ops GROUP BY share",
        &mut |s, r| {
            s.ops = r.get(1)?;
            s.op_bytes = r.get(2)?;
            s.first_seq = r.get(3)?;
            s.head = r.get(4)?;
            Ok(())
        },
    )?;
    each(
        "SELECT share,COUNT(*),MIN(at),MAX(at) FROM op_times_v1 GROUP BY share",
        &mut |s, r| {
            s.untimed_ops = -r.get::<_, i64>(1)?;
            s.first_op_at = r.get(2)?;
            s.last_op_at = r.get(3)?;
            Ok(())
        },
    )?;
    each(
        "SELECT share,COUNT(DISTINCT room),COUNT(*),COALESCE(SUM(length(data)),0)
         FROM live_ops_v1 GROUP BY share",
        &mut |s, r| {
            s.rooms = r.get(1)?;
            s.live_ops = r.get(2)?;
            s.live_bytes = r.get(3)?;
            Ok(())
        },
    )?;
    each(
        "SELECT r.share,MAX(r.updated),SUM(r.retired_head IS NOT NULL),
           SUM(r.epoch IS NOT NULL AND r.epoch<COALESCE(g.epoch,0)),SUM(r.epoch IS NULL)
         FROM live_rooms_v1 r LEFT JOIN groups_v1 g ON g.share=r.share
         GROUP BY r.share",
        &mut |s, r| {
            s.last_live_at = r.get(1)?;
            s.retired_rooms = r.get(2)?;
            s.stale_generation_rooms = r.get(3)?;
            s.unknown_generation_rooms = r.get(4)?;
            Ok(())
        },
    )?;
    each(
        "SELECT share,COUNT(*) FROM live_tombstones_v1 GROUP BY share",
        &mut |s, r| {
            s.pruned_rooms = r.get(1)?;
            Ok(())
        },
    )?;
    each(
        "SELECT share,SUM(device IS NOT NULL),SUM(device IS NULL AND expires>?1),
           SUM(device IS NULL AND expires<=?1)
         FROM members_v1 GROUP BY share",
        &mut |s, r| {
            s.members = r.get(1)?;
            s.pending_invitations = r.get(2)?;
            s.expired_invitations = r.get(3)?;
            Ok(())
        },
    )?;
    each("SELECT share,epoch FROM groups_v1", &mut |s, r| {
        s.epoch = r.get(1)?;
        Ok(())
    })?;
    each(
        "SELECT share,COUNT(*) FROM checkpoints_v1 GROUP BY share",
        &mut |s, r| {
            s.checkpoints = r.get(1)?;
            Ok(())
        },
    )?;
    each(
        "SELECT share,MAX(last_seen) FROM access_v1 GROUP BY share",
        &mut |s, r| {
            s.last_seen = r.get(1)?;
            Ok(())
        },
    )?;
    let pragma = |name: &str| -> rusqlite::Result<i64> {
        tx.query_row(&format!("PRAGMA {name}"), [], |r| r.get(0))
    };
    let database = DatabaseStats {
        path: path.display().to_string(),
        file_bytes: file_size(path),
        journal_bytes: ["-journal", "-wal"]
            .iter()
            .map(|suffix| {
                let mut name = path.as_os_str().to_owned();
                name.push(suffix);
                file_size(Path::new(&name))
            })
            .sum(),
        page_size: pragma("page_size")?,
        pages: pragma("page_count")?,
        free_pages: pragma("freelist_count")?,
    };
    tx.finish()?;
    let mut shares: Vec<ShareStats> = shares
        .into_values()
        .map(|mut s| {
            s.untimed_ops += s.ops;
            s
        })
        .collect();
    shares.sort_by(|a, b| {
        b.payload_bytes()
            .cmp(&a.payload_bytes())
            .then_with(|| a.share.cmp(&b.share))
    });
    Ok(Report {
        generated_at: now,
        database,
        shares,
    })
}

fn slot<'m>(shares: &'m mut BTreeMap<String, ShareStats>, share: &str) -> &'m mut ShareStats {
    shares
        .entry(share.to_owned())
        .or_insert_with(|| ShareStats {
            share: share.to_owned(),
            ..ShareStats::default()
        })
}

fn file_size(path: &Path) -> u64 {
    std::fs::metadata(path).map_or(0, |m| m.len())
}

/// Prints the report as a table or JSON.
///
/// # Errors
/// Fails only if JSON serialization fails.
pub fn print(report: &Report, format: Format) -> Result<()> {
    if format == Format::Json {
        println!("{}", serde_json::to_string_pretty(report)?);
        return Ok(());
    }
    let db = &report.database;
    let free = u64::try_from(db.free_pages * db.page_size).unwrap_or(0);
    println!(
        "Database {}: {} on disk, journal {}, {} in free pages (reclaim with `admin compact`)",
        db.path,
        format_bytes(db.file_bytes),
        format_bytes(db.journal_bytes),
        format_bytes(free)
    );
    if report.shares.is_empty() {
        println!("No shares.");
        return Ok(());
    }
    println!(
        "{:<32}  {:<9}  {:>6}  {:>7}  {:>8}  {:>10}  {:>5}  {:>10}  {:<17}",
        "SHARE", "KIND", "GRANTS", "MEMBERS", "OPS", "LOG", "ROOMS", "LIVE", "LAST ACTIVITY"
    );
    for s in &report.shares {
        println!(
            "{:<32}  {:<9}  {:>6}  {:>7}  {:>8}  {:>10}  {:>5}  {:>10}  {:<17}",
            s.share,
            match s.kind {
                ShareKind::Private => "private",
                ShareKind::Folder => "folder",
                ShareKind::Ungranted => "UNGRANTED",
            },
            s.grants,
            s.members,
            s.ops,
            format_bytes(u64::try_from(s.op_bytes).unwrap_or(0)),
            s.rooms,
            format_bytes(u64::try_from(s.live_bytes).unwrap_or(0)),
            format_time(s.last_activity()),
        );
    }
    for s in &report.shares {
        let mut notes = Vec::new();
        if s.kind == ShareKind::Ungranted {
            notes.push("no grant: unreachable by clients (see `admin purge-share`)".to_owned());
        }
        if s.pending_invitations + s.expired_invitations > 0 {
            notes.push(format!(
                "{} pending and {} expired invitations",
                s.pending_invitations, s.expired_invitations
            ));
        }
        if s.retired_rooms > 0 {
            notes.push(format!("{} retired live rooms", s.retired_rooms));
        }
        if s.stale_generation_rooms > 0 {
            notes.push(format!(
                "{} live rooms from an earlier key generation (may hold unpublished edits)",
                s.stale_generation_rooms
            ));
        }
        if s.unknown_generation_rooms > 0 {
            notes.push(format!(
                "{} live rooms predate tracking",
                s.unknown_generation_rooms
            ));
        }
        if s.untimed_ops > 0 {
            notes.push(format!("{} operations predate tracking", s.untimed_ops));
        }
        if s.first_seq.is_some_and(|first| first > 1) {
            notes.push(format!(
                "history pruned before sequence {}",
                s.first_seq.unwrap_or_default()
            ));
        }
        if s.checkpoints > 0 {
            notes.push(format!("{} registered checkpoints", s.checkpoints));
        }
        if !notes.is_empty() {
            println!("{}: {}", s.share, notes.join("; "));
        }
    }
    Ok(())
}
