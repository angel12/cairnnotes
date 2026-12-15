//! Mac-issued grants allow proposals only. The Mac app owns approval and all note mutations.
use crate::{MAX_BYTES, Vault};
use rustix::fs::{AtFlags, statat};
use serde::{Deserialize, Serialize};
use std::{
    fs, io,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};
use uuid::Uuid;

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

#[derive(Serialize, schemars::JsonSchema)]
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
            || path.chars().any(char::is_control)
        {
            return Err(io::Error::other(
                "invalid path or empty or oversized proposal",
            ));
        }
        let operation = match revision {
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
                "append"
            }
            None if self.allows_create() => {
                let (parent, name) = vault.parent(path)?;
                match statat(parent, name, AtFlags::SYMLINK_NOFOLLOW) {
                    Err(rustix::io::Errno::NOENT) => (),
                    Err(error) => return Err(error.into()),
                    Ok(_) => return Err(io::Error::other("destination exists")),
                }
                "create"
            }
            _ => return Err(io::Error::other("operation not granted")),
        };
        let id = Uuid::new_v4().to_string();
        let mut file = tempfile::NamedTempFile::new_in(&self.folder)?;
        serde_json::to_writer(
            &mut file,
            &Request {
                id: &id,
                operation,
                path,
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
}
