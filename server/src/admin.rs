//! Local administration: `cairn-server admin …`.
//!
//! The interface is deliberately local. Whoever can run it already has filesystem
//! access to the database and grants, so it adds no network attack surface.
//! Everything that removes data is a dry run unless `--apply` (or a reviewed plan
//! digest) is given, and every removal first takes a verified backup.
use crate::{access, backup, retention, stats};
use anyhow::{Context, Result, bail};
use clap::{Args, Parser, Subcommand};
use rusqlite::{Connection, OpenFlags};
use std::{
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// How long admin commands wait for the running server to release its lock.
const BUSY_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Parser)]
#[command(
    name = "cairn-server admin",
    about = "Inspect and maintain a Cairn server's storage. Destructive commands are dry runs by default."
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Storage use by share, with live rooms and tracked activity.
    Stats {
        #[command(flatten)]
        store: Store,
        #[command(flatten)]
        output: Output,
    },
    /// List or revoke access using the existing grants and memberships.
    #[command(subcommand)]
    Access(AccessCommand),
    /// Take or check a consistent, verified backup while the server runs.
    #[command(subcommand)]
    Backup(BackupCommand),
    /// Plan and apply cleanup according to a retention policy.
    #[command(subcommand)]
    Retention(RetentionCommand),
    /// Permanently remove all data of a share that no longer has grants.
    PurgeShare {
        #[command(flatten)]
        store: Store,
        /// Share ID to remove.
        #[arg(long)]
        share: String,
        /// Repeat the share ID to confirm.
        #[arg(long)]
        confirm: Option<String>,
        /// Refuse when the share was active more recently than this.
        #[arg(long, default_value_t = 30)]
        min_idle_days: u32,
        /// Directory for the mandatory verified backup.
        #[arg(long)]
        backup_dir: Option<PathBuf>,
        /// Actually delete. Without it, only report what would be removed.
        #[arg(long)]
        apply: bool,
    },
    /// Rebuild the database file to return free pages to the filesystem.
    Compact {
        /// SQLite database path.
        #[arg(long)]
        db: PathBuf,
    },
}

#[derive(Debug, Subcommand)]
enum AccessCommand {
    /// Show grants, members, last use and retention capability per credential.
    List {
        #[command(flatten)]
        store: Store,
        /// Only this share.
        #[arg(long)]
        share: Option<String>,
        #[command(flatten)]
        output: Output,
    },
    /// Remove one grant from grants.json (an emergency stop for a lost device).
    Revoke {
        /// grants.json to rewrite atomically.
        #[arg(long)]
        grants: PathBuf,
        /// SQLite database path. Needed to revoke a paired device, and deletes the
        /// devices a revoked grant paired.
        #[arg(long)]
        db: Option<PathBuf>,
        /// Share ID of the grant.
        #[arg(long)]
        share: String,
        /// At least 8 leading hex digits of the grant's token hash or paired device hash.
        #[arg(long)]
        token_hash: String,
        /// Allow revoking a shared folder's owner, which locks out every member.
        #[arg(long)]
        allow_owner_lockout: bool,
        /// Actually rewrite the file. Without it, only report the change.
        #[arg(long)]
        apply: bool,
    },
}

#[derive(Debug, Subcommand)]
enum BackupCommand {
    /// Copy the database (and grants) into a new verified backup.
    Create {
        /// SQLite database path.
        #[arg(long)]
        db: PathBuf,
        /// grants.json to store beside the database copy.
        #[arg(long)]
        grants: Option<PathBuf>,
        /// Directory for the backup; created with mode 0700.
        #[arg(long)]
        out: PathBuf,
    },
    /// Check a backup against its manifest.
    Verify {
        /// The backup's .sqlite file.
        file: PathBuf,
    },
    /// Remove old backups that the newest verified backup makes redundant.
    ///
    /// Keeps the --keep newest backups, every pinned backup (those taken by retention
    /// and purges) and every older backup holding data the newest one lacks.
    Prune {
        /// Backup directory.
        #[arg(long)]
        dir: PathBuf,
        /// Number of newest backups always kept.
        #[arg(long, default_value_t = backup::DEFAULT_KEEP)]
        keep: usize,
        /// Actually delete. Without it, only report what would be removed.
        #[arg(long)]
        apply: bool,
    },
}

#[derive(Debug, Subcommand)]
enum RetentionCommand {
    /// Print the default policy as JSON, as a starting point for --policy.
    Policy,
    /// Show what the policy would remove and what is blocked. Changes nothing.
    Plan {
        #[command(flatten)]
        store: Store,
        /// Policy JSON. Defaults apply when omitted.
        #[arg(long)]
        policy: Option<PathBuf>,
        #[command(flatten)]
        output: Output,
    },
    /// Remove exactly the reviewed plan after taking a verified backup.
    Apply {
        #[command(flatten)]
        store: Store,
        /// Policy JSON used for the plan.
        #[arg(long)]
        policy: Option<PathBuf>,
        /// Digest printed by `retention plan`. Apply refuses if the plan changed.
        #[arg(long)]
        plan: String,
        /// Directory for the mandatory verified backup.
        #[arg(long)]
        backup_dir: PathBuf,
    },
}

/// The database and grants of one server.
#[derive(Debug, Args)]
struct Store {
    /// SQLite database path. It must already exist.
    #[arg(long)]
    db: PathBuf,
    /// grants.json the server reads.
    #[arg(long)]
    grants: PathBuf,
}

#[derive(Debug, Args)]
struct Output {
    /// Print machine-readable JSON.
    #[arg(long)]
    json: bool,
}

/// Output format for reports.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Format {
    Text,
    Json,
}

impl From<&Output> for Format {
    fn from(output: &Output) -> Self {
        if output.json { Self::Json } else { Self::Text }
    }
}

/// Runs `cairn-server admin` with the arguments after `admin`.
///
/// # Errors
/// Returns the first failure; nothing destructive is left half done because every
/// removal runs in one SQLite transaction.
pub fn main(args: impl IntoIterator<Item = std::ffi::OsString>) -> Result<()> {
    let cli = Cli::parse_from(std::iter::once("cairn-server admin".into()).chain(args));
    match cli.command {
        Command::Stats { store, output } => {
            let db = open(&store.db)?;
            stats::print(
                &stats::collect(&db, &store.db, &store.grants)?,
                (&output).into(),
            )
        }
        Command::Access(AccessCommand::List {
            store,
            share,
            output,
        }) => {
            let db = open(&store.db)?;
            access::list(&db, &store.grants, share.as_deref(), (&output).into())
        }
        Command::Access(AccessCommand::Revoke {
            grants,
            db,
            share,
            token_hash,
            allow_owner_lockout,
            apply,
        }) => access::revoke(
            &grants,
            db.as_deref().map(open).transpose()?.as_ref(),
            &share,
            &token_hash,
            if allow_owner_lockout {
                access::OwnerLockout::Allow
            } else {
                access::OwnerLockout::Refuse
            },
            Mode::from_apply(apply),
        ),
        Command::Backup(BackupCommand::Create { db, grants, out }) => {
            let path = backup::create(&db, grants.as_deref(), &out)?;
            println!("Verified backup: {}", path.display());
            Ok(())
        }
        Command::Backup(BackupCommand::Verify { file }) => {
            let manifest = backup::verify(&file)?;
            println!(
                "Backup verified: {} shares, {} live rooms, created {}",
                manifest.summary.shares.len(),
                manifest.summary.rooms.len(),
                format_time(Some(manifest.created_at))
            );
            Ok(())
        }
        Command::Backup(BackupCommand::Prune { dir, keep, apply }) => {
            let mode = Mode::from_apply(apply);
            let pruned = backup::prune(&dir, keep, mode)?;
            let verb = if mode == Mode::Apply {
                "Removed"
            } else {
                "Would remove"
            };
            for path in &pruned.removed {
                println!("{verb} {}", path.display());
            }
            for path in &pruned.orphans {
                println!("{verb} leftover {}", path.display());
            }
            for (path, reason) in &pruned.kept {
                println!("Keep {} ({reason})", path.display());
            }
            if mode == Mode::DryRun {
                println!("Dry run: nothing removed. Add --apply to prune.");
            }
            Ok(())
        }
        Command::Retention(RetentionCommand::Policy) => {
            println!(
                "{}",
                serde_json::to_string_pretty(&retention::Policy::default())?
            );
            Ok(())
        }
        Command::Retention(RetentionCommand::Plan {
            store,
            policy,
            output,
        }) => {
            let policy = retention::Policy::load(policy.as_deref())?;
            let db = open(&store.db)?;
            let plan = retention::plan(&db, &store.grants, &policy, now())?;
            retention::print(&plan, (&output).into())
        }
        Command::Retention(RetentionCommand::Apply {
            store,
            policy,
            plan,
            backup_dir,
        }) => {
            let policy = retention::Policy::load(policy.as_deref())?;
            let mut db = open(&store.db)?;
            retention::apply(
                &mut db,
                &store.db,
                &store.grants,
                &policy,
                &plan,
                &backup_dir,
            )
        }
        Command::PurgeShare {
            store,
            share,
            confirm,
            min_idle_days,
            backup_dir,
            apply,
        } => {
            let mut db = open(&store.db)?;
            retention::purge_share(
                &mut db,
                &store.db,
                &store.grants,
                &retention::Purge {
                    share,
                    confirm,
                    min_idle_days,
                    backup_dir,
                    mode: Mode::from_apply(apply),
                },
            )
        }
        Command::Compact { db: path } => {
            let db = open(&path)?;
            let before = std::fs::metadata(&path)?.len();
            db.execute_batch("VACUUM")
                .context("VACUUM needs a moment without server writes; retry or stop the server")?;
            // In WAL mode the rewritten pages reach the file only at a checkpoint.
            if !crate::fold_wal(&db)? {
                eprintln!("The database is being read, so the file shrinks later.");
            }
            let after = std::fs::metadata(&path)?.len();
            println!(
                "Compacted {}: {} -> {}",
                path.display(),
                format_bytes(before),
                format_bytes(after)
            );
            Ok(())
        }
    }
}

/// Whether a destructive command only reports or actually changes data.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    DryRun,
    Apply,
}

impl Mode {
    fn from_apply(apply: bool) -> Self {
        if apply { Self::Apply } else { Self::DryRun }
    }
}

/// Opens an existing database read-write with the server's schema applied.
///
/// Never creates a file: a mistyped path must not yield an empty "healthy" store.
///
/// # Errors
/// Fails when the file is missing, is not a Cairn database or the schema cannot migrate.
pub fn open(path: &Path) -> Result<Connection> {
    if !path.is_file() {
        bail!("no database at {}", path.display());
    }
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("opening {}", path.display()))?;
    db.busy_timeout(BUSY_TIMEOUT)?;
    crate::initialize(&db).with_context(|| format!("migrating {}", path.display()))?;
    Ok(db)
}

/// Opens a database without writing to it, for backups and their verification.
///
/// # Errors
/// Fails when the file is missing or unreadable.
pub fn open_read_only(path: &Path) -> Result<Connection> {
    if !path.is_file() {
        bail!("no database at {}", path.display());
    }
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("opening {}", path.display()))?;
    db.busy_timeout(BUSY_TIMEOUT)?;
    Ok(db)
}

/// Whether `table` exists, so reads of older backups can skip absent tables.
pub fn has_table(db: &Connection, table: &str) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
        [table],
        |r| r.get(0),
    )
}

/// Current Unix time in seconds.
pub fn now() -> i64 {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("system clock is after 1970");
    i64::try_from(elapsed.as_secs()).expect("Unix time fits in i64")
}

/// Formats Unix seconds as `YYYY-MM-DD HH:MMZ`, or `unknown`.
pub fn format_time(unix: Option<i64>) -> String {
    let Some(unix) = unix else {
        return "unknown".to_owned();
    };
    let (days, seconds) = (unix.div_euclid(86_400), unix.rem_euclid(86_400));
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}-{month:02}-{day:02} {:02}:{:02}Z",
        seconds / 3600,
        seconds % 3600 / 60
    )
}

/// Compact UTC stamp for file names: `YYYYMMDDTHHMMSSZ`.
pub fn file_stamp(unix: i64) -> String {
    let (days, seconds) = (unix.div_euclid(86_400), unix.rem_euclid(86_400));
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}{month:02}{day:02}T{:02}{:02}{:02}Z",
        seconds / 3600,
        seconds % 3600 / 60,
        seconds % 60
    )
}

/// Days since 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's algorithm).
fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    (year, month, day)
}

/// Human-readable byte count with binary units.
pub fn format_bytes(bytes: impl Into<u64>) -> String {
    const UNITS: [&str; 5] = ["B", "KiB", "MiB", "GiB", "TiB"];
    let bytes = bytes.into();
    let mut value = bytes as f64;
    let mut unit = 0;
    while value >= 1024.0 && unit + 1 < UNITS.len() {
        value /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{bytes} B")
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}

/// A share ID: 32 lowercase hex digits.
///
/// # Errors
/// Rejects anything else, so a typo cannot select a different share.
pub fn check_share(share: &str) -> Result<()> {
    if !crate::valid_id(share) {
        bail!("expected a share ID of 32 lowercase hex digits, got {share:?}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_known_dates() {
        assert_eq!(format_time(Some(0)), "1970-01-01 00:00Z");
        assert_eq!(format_time(Some(951_782_400)), "2000-02-29 00:00Z");
        assert_eq!(format_time(Some(1_797_292_799)), "2026-12-14 23:59Z");
        assert_eq!(format_time(None), "unknown");
        assert_eq!(file_stamp(1_797_292_799), "20261214T235959Z");
    }

    #[test]
    fn formats_bytes() {
        assert_eq!(format_bytes(512_u64), "512 B");
        assert_eq!(format_bytes(1536_u64), "1.5 KiB");
        assert_eq!(format_bytes(3_u64 * 1024 * 1024 * 1024), "3.0 GiB");
    }
}
