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

    /// Validate first, then persist, then advance the in-memory cursor and indexes.
    pub fn ingest(
        &mut self,
        id: &str,
        envelope: &[u8],
        persist: impl FnOnce() -> Result<()>,
    ) -> Result<()> {
        ensure!(
            super::valid_id(id) && !self.operations.contains(id),
            "invalid or repeated operation"
        );
        ensure!(
            (28..=super::MAX_ENVELOPE).contains(&envelope.len()),
            "invalid envelope size"
        );
        ensure!(
            self.size + envelope.len() <= LIMIT,
            "encrypted history exceeds 256 MiB"
        );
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
                persist()?;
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
                persist()?;
                // Retain references only. Many revisions can reuse the same manifest.
                self.snapshots.insert(version.id, version.manifest);
                self.head = Some(version.id);
            }
            _ => bail!("unknown encrypted record type"),
        }
        self.operations.insert(id.to_owned());
        self.size += envelope.len();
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
    fn rejected_record_does_not_advance_archive() {
        let mut archive = Archive::new("a".repeat(32), &[0; 32]).unwrap();
        for _ in 0..2 {
            let error = archive
                .ingest(&"b".repeat(32), &[0; 64], || {
                    panic!("persisted invalid record")
                })
                .unwrap_err();
            assert!(error.to_string().contains("authentication"));
            assert_eq!(
                (
                    archive.sequence(),
                    archive.size,
                    archive.head,
                    archive.cursor.as_str()
                ),
                (0, 0, None, "start")
            );
        }
    }

    #[test]
    fn persistence_failure_leaves_part_and_snapshot_retryable() {
        let mut archive = Archive::new("a".repeat(32), &[0; 32]).unwrap();
        let id = Uuid::new_v4();
        let manifest = b"[]";
        let snapshot = serde_json::json!({
            "id": id, "manifest": [BASE64_STANDARD.encode(Sha256::digest(manifest))]
        })
        .to_string();
        for (sequence, (path, bytes)) in [
            (":part", manifest.as_slice()),
            (":snapshot", snapshot.as_bytes()),
        ]
        .into_iter()
        .enumerate()
        {
            let operation = format!("{sequence:032x}");
            let iv = [sequence as u8; 12];
            let mut sealed = serde_json::to_vec(&serde_json::json!({
                "fileID": id, "path": path, "bytes": BASE64_STANDARD.encode(bytes)
            }))
            .unwrap();
            let aad = format!("cairn/v1/{}/{operation}", archive.share);
            archive
                .key
                .seal_in_place_append_tag(
                    Nonce::assume_unique_for_key(iv),
                    Aad::from(aad.as_bytes()),
                    &mut sealed,
                )
                .unwrap();
            let envelope = [iv.as_slice(), &sealed].concat();
            let size = archive.size;
            let cursor = archive.cursor.clone();
            let error = archive
                .ingest(&operation, &envelope, || bail!("disk full"))
                .unwrap_err();
            assert_eq!(error.to_string(), "disk full");
            assert_eq!(archive.sequence(), sequence);
            assert_eq!(archive.parts.len(), sequence);
            assert!(archive.snapshots.is_empty());
            assert_eq!(archive.head, None);
            assert_eq!(archive.size, size);
            assert_eq!(archive.cursor, cursor);
            archive.ingest(&operation, &envelope, || Ok(())).unwrap();
        }
        assert_eq!(archive.head, Some(id));
    }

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
