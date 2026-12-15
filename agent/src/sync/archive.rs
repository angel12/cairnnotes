//! Decode the same part and snapshot records as the Apple SyncArchive.
use anyhow::{Context, Result, bail, ensure};
use base64::prelude::*;
use cairn::link_key;
use ring::aead::{self, Aad, LessSafeKey, Nonce, UnboundKey};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use uuid::Uuid;

const LIMIT: usize = 256 * 1024 * 1024;
const MANIFEST_LIMIT: usize = 16 * 1024 * 1024;
type Hash = [u8; 32];

#[derive(Deserialize)]
struct Revision {
    #[serde(rename = "fileID")]
    id: Uuid,
    path: String,
    bytes: String,
}

#[derive(Deserialize)]
struct Snapshot {
    id: Uuid,
    parent: Option<Uuid>,
    manifest: Vec<String>,
}

#[derive(Deserialize)]
struct Entry {
    id: Uuid,
    path: String,
    parts: Vec<String>,
}

pub struct Archive {
    key: LessSafeKey,
    share: String,
    operations: HashSet<String>,
    parts: HashMap<Hash, Vec<u8>>,
    snapshots: HashMap<Uuid, Vec<String>>,
    size: usize,
    pub head: Option<Uuid>,
    pub cursor: String,
}

impl Archive {
    pub fn new(share: String, key: &[u8]) -> Result<Self> {
        let key = UnboundKey::new(&aead::AES_256_GCM, key)
            .map_err(|_| anyhow::anyhow!("invalid pairing key"))?;
        Ok(Self {
            share,
            key: LessSafeKey::new(key),
            operations: HashSet::new(),
            parts: HashMap::new(),
            snapshots: HashMap::new(),
            head: None,
            size: 0,
            cursor: "start".into(),
        })
    }

    pub fn sequence(&self) -> usize {
        self.operations.len()
    }

    pub fn ingest(&mut self, id: &str, envelope: &[u8]) -> Result<()> {
        ensure!(
            super::valid_id(id) && self.operations.insert(id.to_owned()),
            "invalid or repeated operation"
        );
        ensure!(
            (28..=super::MAX_ENVELOPE).contains(&envelope.len()),
            "invalid envelope size"
        );
        self.size += envelope.len();
        ensure!(self.size <= LIMIT, "encrypted history exceeds 256 MiB");
        let (iv, data) = envelope.split_at(12);
        let mut sealed = data.to_vec();
        let aad = format!("cairn/v1/{}/{id}", self.share);
        let plain = self
            .key
            .open_in_place(
                Nonce::assume_unique_for_key(iv.try_into()?),
                Aad::from(aad.as_bytes()),
                &mut sealed,
            )
            .map_err(|_| anyhow::anyhow!("encrypted revision failed authentication"))?;
        let revision: Revision = serde_json::from_slice(plain)?;
        let bytes = BASE64_STANDARD.decode(revision.bytes)?;
        match revision.path.as_str() {
            ":part" => {
                ensure!(bytes.len() <= 384 * 1024, "oversized part");
                self.parts.insert(Sha256::digest(&bytes).into(), bytes);
            }
            ":snapshot" => {
                let version: Snapshot = serde_json::from_slice(&bytes)?;
                ensure!(
                    version.id == revision.id
                        && version.parent == self.head
                        && !self.snapshots.contains_key(&version.id),
                    "snapshot chain changed"
                );
                let manifest = self.join(&version.manifest, MANIFEST_LIMIT)?;
                let entries: Vec<Entry> = serde_json::from_slice(&manifest)?;
                let mut ids = HashSet::new();
                let mut names = HashSet::new();
                let mut total = 0;
                for entry in &entries {
                    ensure!(
                        safe_path(&entry.path)
                            && ids.insert(entry.id)
                            && names.insert(link_key(&entry.path)),
                        "unsafe or duplicate manifest entry"
                    );
                    for hash in &entry.parts {
                        total += self.part(hash)?.len();
                        ensure!(total <= LIMIT, "replica exceeds 256 MiB");
                    }
                }
                // Retain references only. Many revisions can reuse the same manifest.
                self.snapshots.insert(version.id, version.manifest);
                self.head = Some(version.id);
            }
            _ => bail!("unknown encrypted record type"),
        }
        self.cursor = id.to_owned();
        Ok(())
    }

    fn part(&self, hash: &str) -> Result<&[u8]> {
        let digest: Hash = BASE64_STANDARD
            .decode(hash)?
            .try_into()
            .map_err(|_| anyhow::anyhow!("invalid part digest"))?;
        Ok(self
            .parts
            .get(&digest)
            .context("missing authenticated part")?)
    }

    fn join(&self, hashes: &[String], limit: usize) -> Result<Vec<u8>> {
        let mut bytes = Vec::new();
        for hash in hashes {
            let part = self.part(hash)?;
            ensure!(bytes.len() + part.len() <= limit, "oversized snapshot data");
            bytes.extend_from_slice(part);
        }
        Ok(bytes)
    }

    pub fn visit(
        &self,
        version: Uuid,
        mut handle: impl FnMut(&str, &[u8]) -> Result<()>,
    ) -> Result<usize> {
        let hashes = self
            .snapshots
            .get(&version)
            .context("installed snapshot absent from authenticated history")?;
        let entries: Vec<Entry> = serde_json::from_slice(&self.join(hashes, MANIFEST_LIMIT)?)?;
        for entry in &entries {
            handle(&entry.path, &self.join(&entry.parts, LIMIT)?)?;
        }
        Ok(entries.len())
    }
}

fn safe_path(path: &str) -> bool {
    path.len() <= 4096
        && !path.chars().any(char::is_control)
        && !path.contains(['\\', ':', '<', '>', '|', '?', '*'])
        && path
            .split('/')
            .all(|s| !s.is_empty() && !s.starts_with('.') && s.len() <= 255)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn manifest_paths_are_relative_and_visible() {
        assert!(safe_path("Journal/Crête.md"));
        for path in [
            "../Secret.md",
            "//etc/passwd",
            "A//b",
            ".env",
            "A/.trash/note",
            "C:\\note",
            "dir/",
            "file\0.md",
        ] {
            assert!(!safe_path(path));
        }
    }
}
