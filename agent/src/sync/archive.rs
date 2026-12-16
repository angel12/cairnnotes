//! Decode the same part and snapshot records as the Apple SyncArchive.
use anyhow::{Context, Result, bail, ensure};
use base64::prelude::*;
use cairn::link_key;
use ring::aead::{self, Aad, LessSafeKey, Nonce, UnboundKey};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet, hash_map};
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
    /// Latest snapshot in the authenticated chain, installable or not.
    tip: Option<Uuid>,
    /// Latest snapshot whose manifest can be materialized on disk.
    pub head: Option<Uuid>,
    /// The chain tip when it was skipped for an unusable layout, with the reason.
    pub rejected: Option<(Uuid, String)>,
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
            tip: None,
            head: None,
            rejected: None,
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
                        && version.parent == self.tip
                        && !self.snapshots.contains_key(&version.id),
                    "snapshot chain changed"
                );
                let manifest = self.join(&version.manifest, MANIFEST_LIMIT)?;
                let entries: Vec<Entry> = serde_json::from_slice(&manifest)?;
                let mut ids = HashSet::new();
                let mut total = 0;
                for entry in &entries {
                    ensure!(
                        safe_path(&entry.path) && ids.insert(entry.id),
                        "unsafe or duplicate manifest entry"
                    );
                    for hash in &entry.parts {
                        total += self.part(hash)?.len();
                        ensure!(total <= LIMIT, "replica exceeds 256 MiB");
                    }
                }
                // A key holder wrote this snapshot, so it stays in the chain and
                // later snapshots can descend from it. If its paths cannot coexist
                // on disk, keep serving the previous head until a usable one arrives.
                let usable = layout(&entries);
                persist()?;
                // Retain references only. Many revisions can reuse the same manifest.
                self.snapshots.insert(version.id, version.manifest);
                self.tip = Some(version.id);
                match usable {
                    Ok(()) => {
                        self.head = Some(version.id);
                        self.rejected = None;
                    }
                    Err(reason) => self.rejected = Some((version.id, reason.to_string())),
                }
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

/// Reject manifests whose paths cannot all exist in one directory tree on a
/// case- or normalisation-insensitive filesystem: two files with the same
/// `link_key`, a file that is also a folder prefix, or one folder spelled two ways.
fn layout(entries: &[Entry]) -> Result<()> {
    let mut files = HashMap::new();
    let mut folders = HashMap::new();
    for entry in entries {
        if let Some(other) = files.insert(link_key(&entry.path), entry.path.as_str()) {
            bail!(
                "paths {other:?} and {:?} differ only by case or normalisation",
                entry.path
            );
        }
        for (end, _) in entry.path.match_indices('/') {
            let folder = &entry.path[..end];
            match folders.entry(link_key(folder)) {
                hash_map::Entry::Vacant(slot) => {
                    slot.insert(folder);
                }
                hash_map::Entry::Occupied(slot) => ensure!(
                    *slot.get() == folder,
                    "folders {:?} and {folder:?} differ only by case or normalisation",
                    slot.get()
                ),
            }
        }
    }
    for entry in entries {
        if let Some(folder) = folders.get(&link_key(&entry.path)) {
            bail!("{:?} is both a file and the folder {folder:?}", entry.path);
        }
    }
    Ok(())
}

fn safe_path(path: &str) -> bool {
    path.len() <= 4096
        && !path.chars().any(char::is_control)
        && !path.contains(['\\', ':', '<', '>', '|', '?', '*'])
        && path
            .split('/')
            .all(|s| !s.is_empty() && !s.starts_with('.') && s.len() <= 255)
}

/// Seal records the way the Apple writer does, for tests across the sync module.
#[cfg(test)]
pub mod fixture {
    use super::*;

    pub const KEY: [u8; 32] = [7; 32];

    pub fn share() -> String {
        "c".repeat(32)
    }

    pub fn archive() -> Archive {
        Archive::new(share(), &KEY).unwrap()
    }

    #[derive(Default)]
    pub struct Writer {
        parent: Option<Uuid>,
        /// Operation ID and sealed envelope, in server order.
        pub records: Vec<(String, Vec<u8>)>,
    }

    impl Writer {
        fn push(&mut self, file: Uuid, path: &str, bytes: &[u8]) {
            let operation = format!("{:032x}", self.records.len() + 1);
            let iv = [self.records.len() as u8; 12];
            let mut sealed = serde_json::to_vec(&serde_json::json!({
                "fileID": file, "path": path, "bytes": BASE64_STANDARD.encode(bytes)
            }))
            .unwrap();
            let aad = format!("cairn/v1/{}/{operation}", share());
            let key = LessSafeKey::new(UnboundKey::new(&aead::AES_256_GCM, &KEY).unwrap());
            key.seal_in_place_append_tag(
                Nonce::assume_unique_for_key(iv),
                Aad::from(aad.as_bytes()),
                &mut sealed,
            )
            .unwrap();
            self.records
                .push((operation, [iv.as_slice(), &sealed].concat()));
        }

        fn part(&mut self, bytes: &[u8]) -> String {
            self.push(Uuid::new_v4(), ":part", bytes);
            BASE64_STANDARD.encode(Sha256::digest(bytes))
        }

        /// Publish a snapshot of these files as a child of the previous one.
        pub fn snapshot(&mut self, files: &[(&str, &[u8])]) -> Uuid {
            let entries: Vec<_> = files
                .iter()
                .map(|(path, bytes)| {
                    serde_json::json!({
                        "id": Uuid::new_v4(), "path": path, "parts": [self.part(bytes)]
                    })
                })
                .collect();
            let manifest = self.part(&serde_json::to_vec(&entries).unwrap());
            let id = Uuid::new_v4();
            let snapshot = serde_json::json!({
                "id": id, "parent": self.parent, "manifest": [manifest]
            });
            self.push(id, ":snapshot", snapshot.to_string().as_bytes());
            self.parent = Some(id);
            id
        }

        /// Ingest every record the archive has not seen yet.
        pub fn feed(&self, archive: &mut Archive) {
            for (id, envelope) in &self.records[archive.sequence()..] {
                archive.ingest(id, envelope, || Ok(())).unwrap();
            }
        }
    }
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

    #[test]
    fn conflicting_layout_is_skipped_until_a_usable_snapshot_arrives() {
        let nfc = "Journal/Cr\u{e9}te.md";
        let nfd = "Journal/Cre\u{301}te.md";
        for files in [
            [("A", b"x".as_slice()), ("A/b.md", b"y")],
            [("a/b.md", b"x"), ("A", b"y")],
            [("Notes/a.md", b"x"), ("notes/b.md", b"y")],
            [("Note.md", b"x"), ("note.md", b"y")],
            [(nfc, b"x"), (nfd, b"y")],
        ] {
            let mut writer = fixture::Writer::default();
            let good = writer.snapshot(&[("Notes/a.md", b"1"), ("A.md", b"2")]);
            let bad = writer.snapshot(&files);
            let mut archive = fixture::archive();
            writer.feed(&mut archive);
            assert_eq!(archive.head, Some(good), "{files:?}");
            assert_eq!(archive.rejected.as_ref().map(|(id, _)| *id), Some(bad));
            // Restarting from the cache reaches the same state.
            let mut restored = fixture::archive();
            writer.feed(&mut restored);
            assert_eq!(restored.head, Some(good));
            assert_eq!(restored.cursor, archive.cursor);
            // The writer fixes the layout; the child of the bad snapshot installs.
            let fixed = writer.snapshot(&[("Notes/a.md", b"1"), ("Notes/b.md", b"3")]);
            writer.feed(&mut archive);
            assert_eq!(archive.head, Some(fixed));
            assert!(archive.rejected.is_none());
        }
    }

    #[test]
    fn layout_accepts_distinct_paths_and_reports_the_conflict() {
        let entry = |path: &str| Entry {
            id: Uuid::new_v4(),
            path: path.into(),
            parts: vec![],
        };
        layout(&[entry("A.md"), entry("A/b.md"), entry("A/c/d.md")]).unwrap();
        let error = layout(&[entry("A/b.md"), entry("a")]).unwrap_err();
        assert!(
            error.to_string().contains("\"a\" is both a file"),
            "{error}"
        );
    }

    #[test]
    fn hostile_paths_still_fail_without_advancing() {
        let mut writer = fixture::Writer::default();
        writer.snapshot(&[("../escape.md", b"x")]);
        let mut archive = fixture::archive();
        let (last, earlier) = writer.records.split_last().unwrap();
        for (id, envelope) in earlier {
            archive.ingest(id, envelope, || Ok(())).unwrap();
        }
        let error = archive
            .ingest(&last.0, &last.1, || panic!("persisted unsafe snapshot"))
            .unwrap_err();
        assert!(error.to_string().contains("unsafe"));
        assert_eq!((archive.head, archive.rejected.is_none()), (None, true));
    }
}
