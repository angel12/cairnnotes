//! Mac-issued grants allow proposals only. The Mac app owns approval and all note mutations.
use crate::{MAX_BYTES, Vault};
use cairn::link_key;
use rustix::fs::{AtFlags, Dir, statat};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    fs, io,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};
use uuid::Uuid;

/// Undecided proposals one grant may have waiting for review.
pub const MAX_PENDING: usize = 50;
/// Total size of the undecided proposal files of one grant.
pub const MAX_PENDING_BYTES: u64 = 32 * 1024 * 1024;

#[derive(Deserialize, PartialEq)]
struct Policy {
    id: String,
    device: u64,
    inode: u64,
    active: bool,
    create: bool,
    append: bool,
}

pub struct Grant {
    folder: PathBuf,
    policy: Policy,
}

#[derive(Debug, Serialize, schemars::JsonSchema)]
pub struct Receipt {
    pub id: String,
    pub status: String,
}

#[derive(Serialize)]
struct Request<'a> {
    id: &'a str,
    operation: &'a str,
    path: &'a str,
    text: &'a str,
    revision: Option<&'a str>,
}

/// The fields of a queued proposal that make two proposals the same change.
#[derive(Deserialize)]
struct Queued {
    id: String,
    operation: String,
    path: String,
    text: String,
    revision: Option<String>,
}

impl Grant {
    pub fn open(folder: &Path, vault: &Vault) -> io::Result<Self> {
        let policy = Self::load(folder)?;
        let root = vault.0.metadata()?;
        if !policy.active
            || policy.device != root.dev()
            || policy.inode != root.ino()
            || folder.file_name() != Some(std::ffi::OsStr::new(&policy.id))
            || Uuid::parse_str(&policy.id).is_err()
        {
            return Err(io::Error::other("inactive grant or wrong vault folder"));
        }
        Ok(Self {
            folder: folder.to_owned(),
            policy,
        })
    }

    fn load(folder: &Path) -> io::Result<Policy> {
        // The proposal inbox is writable. Only read policy from its Mac-owned sibling.
        let inbox = folder
            .parent()
            .filter(|p| p.ends_with("Agents"))
            .ok_or_else(|| io::Error::other("expected a Cairn grant directory"))?;
        let id = folder
            .file_name()
            .ok_or_else(|| io::Error::other("missing grant id"))?;
        if !folder.symlink_metadata()?.is_dir() {
            return Err(io::Error::other("invalid grant inbox"));
        }
        let bytes = fs::read(inbox.with_file_name("AgentGrants").join(id))?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    pub fn check(&self) -> io::Result<()> {
        if Self::load(&self.folder)? != self.policy {
            return Err(io::Error::other("grant revoked or changed"));
        }
        Ok(())
    }

    pub fn allows_create(&self) -> bool {
        self.policy.create
    }
    pub fn allows_append(&self) -> bool {
        self.policy.append
    }

    pub fn propose(
        &self,
        vault: &Vault,
        path: &str,
        text: &str,
        revision: Option<&str>,
    ) -> io::Result<Receipt> {
        self.check()?;
        let root = vault.0.metadata()?;
        if (root.dev(), root.ino()) != (self.policy.device, self.policy.inode) {
            return Err(io::Error::other("wrong vault folder"));
        }
        if text.is_empty()
            || text.len() as u64 > MAX_BYTES
            || path.contains([':', '<', '>', '|', '?', '*'])
        {
            return Err(io::Error::other(
                "invalid path or empty or oversized proposal",
            ));
        }
        // Record the stored spelling so review shows, and approval opens, the existing note.
        let (operation, path) = match revision {
            Some(expected) if self.allows_append() => {
                let note = vault.read(path)?;
                if expected != note.revision {
                    return Err(io::Error::other(
                        "note changed, read it again before proposing",
                    ));
                }
                if (note.body.len() + text.len()) as u64 > MAX_BYTES {
                    return Err(io::Error::other("result exceeds 4 MiB"));
                }
                ("append", note.path)
            }
            None if self.allows_create() => {
                let (parent, prefix, name) = vault.locate(path)?;
                // Reject names that differ from an existing entry only in case or Unicode
                // normalisation. Links could not tell them apart.
                let exists = match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
                    Err(rustix::io::Errno::NOENT) => crate::spelling(&parent, name)?.is_some(),
                    Err(error) => return Err(error.into()),
                    Ok(_) => true,
                };
                if exists {
                    return Err(io::Error::other("destination exists"));
                }
                ("create", prefix + name)
            }
            _ => return Err(io::Error::other("operation not granted")),
        };
        // Serialize proposals from concurrent processes so the limits hold.
        let inbox = fs::File::open(&self.folder)?;
        inbox.lock()?;
        self.check_pending(&Queued {
            id: String::new(),
            operation: operation.into(),
            path: path.clone(),
            text: text.into(),
            revision: revision.map(Into::into),
        })?;
        let id = Uuid::new_v4().to_string();
        let mut file = tempfile::NamedTempFile::new_in(&self.folder)?;
        serde_json::to_writer(
            &mut file,
            &Request {
                id: &id,
                operation,
                path: &path,
                text,
                revision,
            },
        )?;
        file.as_file().sync_all()?;
        self.check()?;
        file.persist_noclobber(self.folder.join(format!("{id}.request")))?;
        Ok(Receipt {
            id,
            status: "Pending review in Cairn. No note has changed.".into(),
        })
    }

    /// Cairn records each decision in a sibling directory before removing the inbox copy.
    /// A leftover copy with a decision is not pending and does not count.
    fn decided(&self) -> HashSet<String> {
        let (Some(id), Some(inbox)) = (self.folder.file_name(), self.folder.parent()) else {
            return HashSet::new();
        };
        let journal = inbox.with_file_name("AgentDecisions").join(id);
        let Ok(names) = fs::read_dir(journal) else {
            return HashSet::new();
        };
        names
            .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
            .collect()
    }

    /// Refuse a proposal over the pending limits or identical to one already pending.
    fn check_pending(&self, proposal: &Queued) -> io::Result<()> {
        let decided = self.decided();
        let mut pending = Vec::new();
        let mut bytes = 0;
        for entry in Dir::read_from(fs::File::open(&self.folder)?)? {
            let entry = entry?;
            let Ok(name) = entry.file_name().to_str() else {
                continue;
            };
            if !name.ends_with(".request") || decided.contains(name) {
                continue;
            }
            let file = self.folder.join(name);
            // Only regular files are proposals. Anything else must not block the grant.
            let Ok(size) =
                fs::symlink_metadata(&file).map(|meta| if meta.is_file() { meta.len() } else { 0 })
            else {
                continue;
            };
            bytes += size;
            pending.push((file, size));
        }
        // The size on disk: JSON escaping can make a proposal several times its text.
        let size = (serde_json::to_string(&proposal.text)?.len()
            + serde_json::to_string(&proposal.path)?.len()) as u64;
        if pending.len() >= MAX_PENDING || bytes + size > MAX_PENDING_BYTES {
            return Err(io::Error::other(format!(
                "{} proposals ({} KiB) already await review, and the limit is {MAX_PENDING} \
                 proposals or {} MiB. Ask the user to review pending proposals in Cairn \
                 before proposing more.",
                pending.len(),
                bytes / 1024,
                MAX_PENDING_BYTES / 1024 / 1024,
            )));
        }
        let key = link_key(&proposal.path);
        for (file, size) in pending {
            // An oversized or unreadable file cannot be the same proposal.
            if size > 2 * MAX_BYTES + 4096 {
                continue;
            }
            let Some(queued) = fs::read(&file)
                .ok()
                .and_then(|bytes| serde_json::from_slice::<Queued>(&bytes).ok())
            else {
                continue;
            };
            if queued.operation == proposal.operation
                && queued.text == proposal.text
                && queued.revision == proposal.revision
                && link_key(&queued.path) == key
            {
                return Err(io::Error::other(format!(
                    "an identical proposal is already pending review as {}; do not resubmit it",
                    queued.id
                )));
            }
        }
        Ok(())
    }
}
