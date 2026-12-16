//! Access review and emergency revocation using the existing grants file and
//! app-managed memberships. Membership changes that need new folder keys stay with
//! the owner's app; the server can only withdraw a grant.
use crate::{
    Grant,
    admin::{Format, Mode, check_share, file_stamp, format_time, now},
};
use anyhow::{Context, Result, bail, ensure};
use rusqlite::{Connection, OptionalExtension, params};
use serde::Serialize;
use std::{
    fs::{self, File, OpenOptions},
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::Path,
};

/// Shortest token-hash prefix accepted to select a grant.
const MIN_PREFIX: usize = 8;

/// Where a credential comes from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Source {
    /// A private device grant in grants.json.
    Grant,
    /// A private device authorized by an editor grant.
    Paired,
    /// The owner grant of a shared folder.
    Owner,
    /// A device that claimed a shared-folder invitation.
    Member,
    /// An invitation not yet claimed.
    Invitation,
}

/// One credential with its recorded use. Times are Unix seconds.
#[derive(Debug, Clone, Serialize)]
pub struct Credential {
    pub share: String,
    pub source: Source,
    /// Token hash (grants) or device hash (members); absent for invitations.
    pub hash: Option<String>,
    pub role: String,
    pub label: Option<String>,
    pub member_id: Option<String>,
    pub expires: Option<i64>,
    pub first_seen: Option<i64>,
    pub last_seen: Option<i64>,
    /// When the device last advertised the retention contract.
    pub retention_capable_at: Option<i64>,
    /// Highest snapshot-log sequence the device confirmed it stored.
    pub cursor: Option<i64>,
}

/// Lists every credential, optionally for one share.
///
/// # Errors
/// Fails on SQLite errors or invalid grants.
pub fn list(db: &Connection, grants: &Path, only: Option<&str>, format: Format) -> Result<()> {
    if let Some(share) = only {
        check_share(share)?;
    }
    let credentials = collect(db, grants, only)?;
    if format == Format::Json {
        println!("{}", serde_json::to_string_pretty(&credentials)?);
        return Ok(());
    }
    if credentials.is_empty() {
        println!("No credentials.");
        return Ok(());
    }
    println!(
        "{:<32}  {:<10}  {:<12}  {:<6}  {:<20}  {:<17}  {:>6}  {:<9}",
        "SHARE", "SOURCE", "HASH", "ROLE", "LABEL", "LAST SEEN", "CURSOR", "RETENTION"
    );
    let at = now();
    for c in &credentials {
        let last_seen = match (c.source, c.expires) {
            (Source::Invitation, Some(expires)) if expires <= at => {
                format!("expired {}", format_time(Some(expires)))
            }
            (Source::Invitation, expires) | (Source::Paired, expires @ Some(_)) => {
                format!("until {}", format_time(expires))
            }
            _ if c.last_seen.is_none() => "never recorded".to_owned(),
            _ => format_time(c.last_seen),
        };
        println!(
            "{:<32}  {:<10}  {:<12}  {:<6}  {:<20}  {:<17}  {:>6}  {:<9}",
            c.share,
            match c.source {
                Source::Paired => "paired",
                Source::Grant => "grant",
                Source::Owner => "owner",
                Source::Member => "member",
                Source::Invitation => "invitation",
            },
            c.hash.as_deref().map_or("-", |h| &h[..12.min(h.len())]),
            c.role,
            c.label.as_deref().unwrap_or("-"),
            last_seen,
            c.cursor.map_or_else(|| "-".to_owned(), |n| n.to_string()),
            if c.retention_capable_at.is_some() {
                "yes"
            } else {
                "no"
            },
        );
    }
    Ok(())
}

/// Whether revoking an owner grant, which locks out every member, is permitted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OwnerLockout {
    Refuse,
    Allow,
}

/// Removes the one grant or paired device of `share` whose hash starts with `prefix`.
///
/// The file is replaced atomically with the same owner and mode, a timestamped copy
/// of the previous file is kept beside it, and the result is validated exactly as the
/// server validates it, so a mistake cannot leave the server failing open.
///
/// With `db`, paired devices can be selected too, and revoking a grant also deletes
/// the devices it paired. Without it, the server deletes those on its next request.
///
/// # Errors
/// Refuses ambiguous or missing matches, owner grants without [`OwnerLockout::Allow`],
/// and any filesystem failure before the rename.
pub fn revoke(
    grants_path: &Path,
    db: Option<&Connection>,
    share: &str,
    prefix: &str,
    lockout: OwnerLockout,
    mode: Mode,
) -> Result<()> {
    check_share(share)?;
    ensure!(
        prefix.len() >= MIN_PREFIX
            && prefix.len() <= 64
            && prefix
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()),
        "--token-hash needs {MIN_PREFIX} to 64 lowercase hex digits"
    );
    let original =
        fs::read(grants_path).with_context(|| format!("reading {}", grants_path.display()))?;
    let grants: Vec<Grant> = crate::parse_grants(&original)
        .map_err(|err| anyhow::anyhow!("{err}"))
        .context("the current grants file is invalid; repair it before revoking")?;
    let matches: Vec<usize> = grants
        .iter()
        .enumerate()
        .filter(|(_, g)| g.share == share && g.token_hash.starts_with(prefix))
        .map(|(i, _)| i)
        .collect();
    let paired: Vec<(String, String)> = match db {
        Some(db) => db
            .prepare(
                "SELECT device,parent FROM private_pairings
                 WHERE share=?1 AND substr(device,1,length(?2))=?2",
            )?
            .query_map(params![share, prefix], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?,
        None => Vec::new(),
    };
    let index = match (matches.as_slice(), paired.as_slice()) {
        ([index], []) => *index,
        ([], [(device, parent)]) => {
            let db = db.context("a pairing matched without a database")?;
            println!(
                "Revoke paired device {} of share {share} (paired by grant {})",
                &device[..16],
                &parent[..16.min(parent.len())]
            );
            if mode == Mode::DryRun {
                println!("Dry run: database unchanged. Add --apply to revoke.");
                return Ok(());
            }
            crate::pairing::remove(db, share, device)?;
            println!("Revoked. The device loses access on its next request.");
            return Ok(());
        }
        ([], []) if db.is_none() => bail!(
            "no grant of share {share} has a token hash starting with {prefix} \
             (pass --db to also search paired devices)"
        ),
        ([], []) => {
            bail!("no grant or paired device of share {share} has a hash starting with {prefix}")
        }
        (grants, paired) => bail!(
            "{} credentials match {prefix}; give more digits",
            grants.len() + paired.len()
        ),
    };
    let target = &grants[index];
    if target.owner && lockout == OwnerLockout::Refuse {
        bail!(
            "this is the owner grant of a shared folder; revoking it locks out every member. \
             Pass --allow-owner-lockout if that is intended"
        );
    }
    let children = match db {
        Some(db) if crate::pairing::can_pair(target) => {
            crate::pairing::children(db, share, &target.token_hash, now())?.len()
        }
        _ => 0,
    };
    println!(
        "Revoke {} grant {} of share {share}{}{}",
        if target.write { "editor" } else { "viewer" },
        &target.token_hash[..16],
        if target.owner {
            " (folder owner: every member loses access)"
        } else {
            ""
        },
        if children > 0 {
            format!(" and the {children} devices it paired")
        } else {
            String::new()
        }
    );
    if mode == Mode::DryRun {
        println!("Dry run: grants file unchanged. Add --apply to revoke.");
        return Ok(());
    }
    let mut remaining = grants;
    let target = remaining.remove(index);
    let backup = replace_grants(grants_path, &original, &remaining)?;
    if let Some(db) = db {
        // After the rename, so a failed rewrite leaves the pairings in place.
        crate::pairing::remove_children(db, share, &target.token_hash)?;
    }
    println!(
        "Revoked. The server applies it on the next request. Previous file kept as {backup}.\n\
         Also run `python3 deploy/pair.py revoke <device>` on the administrator machine, or a later \
         `pair.py export` will restore this grant."
    );
    Ok(())
}

/// Writes a new file with the permissions and ownership of `like`.
fn write_like(path: &Path, bytes: &[u8], like: &fs::Metadata) -> Result<()> {
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("creating {}", path.display()))?;
    file.write_all(bytes)?;
    // The server may run as another user (UID 10001 in Compose); keep it able to read.
    if (file.metadata()?.uid(), file.metadata()?.gid()) != (like.uid(), like.gid()) {
        std::os::unix::fs::fchown(&file, Some(like.uid()), Some(like.gid())).with_context(
            || {
                let _ = fs::remove_file(path);
                format!(
                    "keeping owner {}:{} of the grants file (run as that user or root)",
                    like.uid(),
                    like.gid()
                )
            },
        )?;
    }
    file.set_permissions(fs::Permissions::from_mode(like.mode() & 0o7777))?;
    file.sync_all()?;
    Ok(())
}

/// Shared by the CLI and the authenticated console.
pub fn collect(db: &Connection, grants: &Path, only: Option<&str>) -> Result<Vec<Credential>> {
    let grants = crate::load_grants(grants)
        .map_err(|err| anyhow::anyhow!("{err}"))
        .with_context(|| format!("reading {}", grants.display()))?;
    let mut credentials = Vec::new();
    for grant in grants.iter().filter(|g| only.is_none_or(|s| s == g.share)) {
        let credential = Credential {
            share: grant.share.clone(),
            source: if grant.owner {
                Source::Owner
            } else {
                Source::Grant
            },
            hash: Some(if grant.owner {
                crate::web::effective(db, &grant.share, &grant.token_hash)?
            } else {
                grant.token_hash.clone()
            }),
            role: if grant.write { "editor" } else { "viewer" }.to_owned(),
            label: None,
            member_id: None,
            expires: None,
            first_seen: None,
            last_seen: None,
            retention_capable_at: None,
            cursor: None,
        };
        if crate::pairing::can_pair(grant) {
            for child in crate::pairing::children(db, &grant.share, &grant.token_hash, now())? {
                credentials.push(Credential {
                    source: Source::Paired,
                    hash: Some(child.device),
                    label: Some(format!(
                        "{} by {}",
                        if child.expires.is_some() {
                            "Unused code"
                        } else {
                            "Paired"
                        },
                        &grant.token_hash[..12]
                    )),
                    expires: child.expires,
                    ..credential.clone()
                });
            }
        }
        credentials.push(credential);
    }
    let mut stmt = db.prepare(
        "SELECT share,id,label,role,expires,device FROM members_v1
         WHERE ?1 IS NULL OR share=?1 ORDER BY share,label,id",
    )?;
    let members = stmt.query_map([only], |r| {
        let device: Option<String> = r.get(5)?;
        Ok(Credential {
            share: r.get(0)?,
            source: if device.is_some() {
                Source::Member
            } else {
                Source::Invitation
            },
            member_id: Some(r.get(1)?),
            label: Some(r.get(2)?),
            role: r.get(3)?,
            expires: device.is_none().then(|| r.get(4)).transpose()?,
            hash: device,
            first_seen: None,
            last_seen: None,
            retention_capable_at: None,
            cursor: None,
        })
    })?;
    for member in members {
        credentials.push(member?);
    }
    for credential in &mut credentials {
        let Some(hash) = &credential.hash else {
            continue;
        };
        if let Some((first, last, capable, cursor)) = db
            .query_row(
                "SELECT first_seen,last_seen,capable_at,cursor FROM access_v1
                 WHERE share=?1 AND credential=?2",
                params![credential.share, hash],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?
        {
            credential.first_seen = Some(first);
            credential.last_seen = Some(last);
            credential.retention_capable_at = capable;
            credential.cursor = Some(cursor);
        }
    }
    credentials.sort_by(|a, b| a.share.cmp(&b.share));
    Ok(credentials)
}

pub fn add_owner(path: &Path, share: &str, token_hash: &str) -> Result<()> {
    let original = fs::read(path)?;
    let mut grants = crate::parse_grants(&original).map_err(|e| anyhow::anyhow!("{e}"))?;
    ensure!(
        !grants.iter().any(|g| g.share == share),
        "share already exists"
    );
    grants.push(Grant {
        share: share.to_owned(),
        token_hash: token_hash.to_owned(),
        write: true,
        folder_only: true,
        owner: true,
    });
    replace_grants(path, &original, &grants)?;
    Ok(())
}

/// Previous grants files kept beside the live one, newest first; older copies are pruned.
const BACKUPS_KEPT: usize = 5;

/// Removes a staged file unless it was put in place.
struct Staged<'a>(Option<&'a Path>);

impl Drop for Staged<'_> {
    fn drop(&mut self) {
        if let Some(path) = self.0 {
            let _ = fs::remove_file(path);
        }
    }
}

fn replace_grants(grants_path: &Path, original: &[u8], remaining: &[Grant]) -> Result<String> {
    let mut bytes = serde_json::to_vec_pretty(remaining)?;
    bytes.push(b'\n');
    let reparsed = crate::parse_grants(&bytes).map_err(|err| anyhow::anyhow!("{err}"))?;
    ensure!(reparsed == remaining, "rewritten grants do not round-trip");
    let metadata = fs::metadata(grants_path)?;
    let dir = grants_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let name = grants_path
        .file_name()
        .context("grants path has no file name")?
        .to_string_lossy();
    // Zero-padded so names made in the same second still sort as text.
    let stamp = format!(
        "{}-{:010}",
        file_stamp(now()),
        getrandom::u32().map_err(|e| anyhow::anyhow!("{e}"))?
    );
    let backup_name = format!("{name}.{stamp}.bak");
    let backup = dir.join(&backup_name);
    let temporary = dir.join(format!(".{name}.{stamp}.tmp"));
    // Neither staged file outlives a failure; only a completed replacement keeps the backup.
    let mut staged_temporary = Staged(Some(&temporary));
    write_like(&temporary, &bytes, &metadata)?;
    ensure!(fs::read(grants_path)? == original, "grants changed");
    let mut staged_backup = Staged(Some(&backup));
    write_like(&backup, original, &metadata)?;
    ensure!(fs::read(grants_path)? == original, "grants changed");
    fs::rename(&temporary, grants_path)
        .with_context(|| format!("replacing {}", grants_path.display()))?;
    staged_temporary.0 = None;
    staged_backup.0 = None;
    File::open(dir)?.sync_all()?;
    prune_backups(dir, &name, &backup_name);
    Ok(backup_name)
}

/// Keeps the newest `BACKUPS_KEPT` previous grants files, always including `keep`.
/// Stamps sort chronologically, so name order is age order. Failures only leave extra copies.
fn prune_backups(dir: &Path, name: &str, keep: &str) {
    let prefix = format!("{name}.");
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut older: Vec<String> = entries
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .filter(|file| {
            file.as_str() != keep
                && file.ends_with(".bak")
                && file
                    .strip_prefix(&prefix)
                    .is_some_and(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
        })
        .collect();
    older.sort_unstable_by(|a, b| b.cmp(a));
    for file in older.iter().skip(BACKUPS_KEPT - 1) {
        let _ = fs::remove_file(dir.join(file));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn grant(share: char) -> Grant {
        Grant {
            share: share.to_string().repeat(32),
            token_hash: share.to_string().repeat(64),
            write: true,
            folder_only: false,
            owner: false,
        }
    }

    fn files(dir: &Path) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }

    fn scratch(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("cairn-access-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn rewrites_keep_a_bounded_number_of_backups() {
        let dir = scratch("backups");
        let path = dir.join("grants.json");
        let mut grants = vec![grant('a')];
        fs::write(&path, serde_json::to_vec(&grants).unwrap()).unwrap();
        // An unrelated file that merely looks similar is never touched.
        fs::write(dir.join("grants.json.notes.bak"), b"keep").unwrap();
        let mut last = String::new();
        for share in ['b', 'c', 'd', 'e', 'f', '0', '1', '2'] {
            let original = fs::read(&path).unwrap();
            grants.push(grant(share));
            last = replace_grants(&path, &original, &grants).unwrap();
        }
        let names = files(&dir);
        let backups: Vec<_> = names
            .iter()
            .filter(|n| n.ends_with(".bak") && n.as_str() != "grants.json.notes.bak")
            .collect();
        assert_eq!(backups.len(), BACKUPS_KEPT, "{names:?}");
        assert!(names.contains(&last), "the newest backup is kept");
        assert!(names.contains(&"grants.json.notes.bak".to_owned()));
        assert!(!names.iter().any(|n| n.ends_with(".tmp")), "{names:?}");
        assert_eq!(crate::load_grants(&path).unwrap(), grants);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_concurrent_change_leaves_no_staged_files() {
        let dir = scratch("changed");
        let path = dir.join("grants.json");
        fs::write(&path, serde_json::to_vec(&vec![grant('a')]).unwrap()).unwrap();
        let stale = serde_json::to_vec(&Vec::<Grant>::new()).unwrap();
        let err = replace_grants(&path, &stale, &[grant('b')]).unwrap_err();
        assert!(err.to_string().contains("grants changed"), "{err:#}");
        assert_eq!(files(&dir), ["grants.json"]);
        fs::remove_dir_all(&dir).unwrap();
    }
}
