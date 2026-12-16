//! Session behavior for the Linux shell. Parsing and link resolution stay in `cairn`.

use cairn_linux::{Reload, SessionError, Vault};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

#[test]
fn filter_folds_case_through_the_shared_key() {
    let paths = vec![
        "North/Camp.md".to_owned(),
        "Crête.md".to_owned(),
        "Pack list.md".to_owned(),
    ];
    assert_eq!(
        cairn_linux::matching_notes(&paths, "camp"),
        ["North/Camp.md"]
    );
    assert_eq!(cairn_linux::matching_notes(&paths, "crête"), ["Crête.md"]);
    assert_eq!(
        cairn_linux::matching_notes(&paths, ""),
        paths.iter().map(String::as_str).collect::<Vec<_>>()
    );
}

fn fixture() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures/Vault")
}

fn empty() -> (tempfile::TempDir, Vault) {
    let dir = tempfile::tempdir().unwrap();
    let vault = Vault::open(dir.path()).unwrap();
    (dir, vault)
}

fn file(dir: &Path, name: &str) -> PathBuf {
    dir.join(name)
}

#[test]
fn scans_the_fixture_vault_and_resolves_links() {
    let vault = Vault::open(fixture()).unwrap();
    let list = vault.list().unwrap();
    assert!(list.paths.iter().any(|path| path == "Welcome.md"));
    assert!(list.paths.iter().any(|path| path == "North/Camp.md"));
    assert!(list.paths.iter().any(|path| path == "Crête.md"));
    assert!(
        list.paths
            .iter()
            .all(|path| !path.split('/').any(|part| part.starts_with('.')))
    );
    assert!(
        !list
            .paths
            .iter()
            .any(|path| path.ends_with(".png") || path.ends_with(".canvas"))
    );

    let welcome = vault.read("Welcome.md").unwrap();
    assert!(welcome.text.contains("Trail journal"));
    let links = vault.links(&welcome, &list.paths);
    assert!(
        links
            .iter()
            .any(|link| link.note.as_deref() == Some("North/Camp.md"))
    );
    assert!(
        links
            .iter()
            .any(|link| link.note.as_deref() == Some("Pack list.md"))
    );
    assert!(
        links
            .iter()
            .any(|link| link.target == "Camp" && link.note.is_none())
    );
    assert!(
        links
            .iter()
            .any(|link| link.embed && link.target.contains("Flag.png"))
    );
}

#[test]
fn unchanged_save_keeps_the_same_file_and_crlf_bytes() {
    let (dir, vault) = empty();
    let note = vault.create("Notes/Day.md", "one\r\ntwo\r\n").unwrap();
    let path = file(dir.path(), "Notes/Day.md");
    let before = fs::metadata(&path).unwrap();
    let saved = vault.save(&note).unwrap();
    let after = fs::metadata(&path).unwrap();
    assert_eq!(before.ino(), after.ino());
    assert_eq!(before.modified().unwrap(), after.modified().unwrap());
    assert_eq!(fs::read(&path).unwrap(), b"one\r\ntwo\r\n");
    assert_eq!(saved.text, note.text);
    assert!(
        vault
            .list()
            .unwrap()
            .paths
            .iter()
            .any(|path| path == "Notes/Day.md")
    );
}

#[test]
fn save_replaces_bytes_only_when_the_note_still_matches() {
    let (dir, vault) = empty();
    let mut note = vault.create("A.md", "alpha\n").unwrap();
    note.text = "beta\n".into();
    let saved = vault.save(&note).unwrap();
    let path = file(dir.path(), "A.md");
    assert_eq!(fs::read(&path).unwrap(), b"beta\n");
    assert_eq!(saved.original, b"beta\n");

    fs::write(&path, b"outside\n").unwrap();
    let mut stale = saved.clone();
    stale.text = "gamma\n".into();
    let error = vault.save(&stale).unwrap_err();
    assert!(matches!(error, SessionError::Changed));
    assert_eq!(fs::read(&path).unwrap(), b"outside\n");
}

#[test]
fn create_refuses_to_replace_an_existing_note() {
    let (dir, vault) = empty();
    vault.create("A.md", "keep\n").unwrap();
    let error = vault.create("A.md", "replace\n").unwrap_err();
    assert!(matches!(error, SessionError::AlreadyExists));
    assert_eq!(fs::read(file(dir.path(), "A.md")).unwrap(), b"keep\n");
}

#[test]
fn refuses_symlink_escape_hard_links_and_unsafe_paths() {
    let (dir, vault) = empty();
    fs::write(file(dir.path(), "A.md"), b"inside\n").unwrap();
    let linked_root = dir.path().join("linked-root");
    std::os::unix::fs::symlink(dir.path(), &linked_root).unwrap();
    let via_link = Vault::open(&linked_root).unwrap();
    assert_eq!(via_link.read("A.md").unwrap().text, "inside\n");

    let outside = dir.path().join("outside");
    fs::create_dir(&outside).unwrap();
    std::os::unix::fs::symlink(&outside, file(dir.path(), "escape")).unwrap();
    std::os::unix::fs::symlink("A.md", file(dir.path(), "Link.md")).unwrap();
    fs::hard_link(file(dir.path(), "A.md"), file(dir.path(), "Hard.md")).unwrap();

    assert!(vault.create("escape/Secret.md", "nope\n").is_err());
    assert!(fs::read_dir(&outside).unwrap().next().is_none());
    assert!(matches!(
        vault.read("Link.md").unwrap_err(),
        SessionError::UnsafePath
    ));
    assert!(matches!(
        vault.read("Hard.md").unwrap_err(),
        SessionError::UnsafePath
    ));
    assert!(matches!(
        vault.read("A.md").unwrap_err(),
        SessionError::UnsafePath
    ));
    assert!(matches!(
        vault.read("../outside").unwrap_err(),
        SessionError::UnsafePath
    ));
    assert!(matches!(
        vault.read("/etc/passwd").unwrap_err(),
        SessionError::UnsafePath
    ));
    assert!(matches!(
        vault.read(".hidden/Note.md").unwrap_err(),
        SessionError::UnsafePath
    ));
    assert_eq!(fs::read(file(dir.path(), "A.md")).unwrap(), b"inside\n");
}

#[test]
fn rejects_non_utf8_and_oversized_notes_without_rewriting_them() {
    let (dir, vault) = empty();
    let bad = file(dir.path(), "Bad.md");
    fs::write(&bad, [0xff, 0xfe, b'a']).unwrap();
    assert!(matches!(
        vault.read("Bad.md").unwrap_err(),
        SessionError::NotUtf8
    ));
    assert_eq!(fs::read(&bad).unwrap(), [0xff, 0xfe, b'a']);

    let huge = file(dir.path(), "Huge.md");
    let file = fs::File::create(&huge).unwrap();
    file.set_len(cairn_linux::MAX_NOTE_BYTES + 1).unwrap();
    assert!(matches!(
        vault.read("Huge.md").unwrap_err(),
        SessionError::TooLarge
    ));
    assert_eq!(
        fs::metadata(&huge).unwrap().len(),
        cairn_linux::MAX_NOTE_BYTES + 1
    );
}

#[test]
fn reconcile_merges_disjoint_edits_and_keeps_conflicts_on_disk() {
    let (dir, vault) = empty();
    let original = "🌲 lake at sunrise\r\n";
    let mut note = vault.create("Welcome.md", original).unwrap();
    note.text = "🌲 lake 🐟 at sunrise\r\n".into();
    let path = file(dir.path(), "Welcome.md");
    fs::write(&path, "🌲 lake at dawn\r\n").unwrap();

    let Reload::Updated(merged) = vault.reconcile(&note).unwrap() else {
        panic!("disjoint edits should merge");
    };
    assert_eq!(merged.text, "🌲 lake 🐟 at dawn\r\n");
    assert_eq!(
        fs::read(&path).unwrap(),
        b"\xF0\x9F\x8C\xB2 lake at dawn\r\n"
    );
    // Disk stays on the external edit until an explicit save.
    let saved = vault.save(&merged).unwrap();
    assert_eq!(saved.text, "🌲 lake 🐟 at dawn\r\n");
    assert_eq!(fs::read(&path).unwrap(), saved.text.as_bytes());

    let mut overlap = vault.read("Welcome.md").unwrap();
    overlap.text = "axc".into();
    fs::write(&path, b"ayc").unwrap();
    assert!(matches!(
        vault.reconcile(&overlap).unwrap(),
        Reload::Conflict
    ));
    assert_eq!(fs::read(&path).unwrap(), b"ayc");

    let clean = vault.read("A.md");
    assert!(matches!(clean.unwrap_err(), SessionError::NotFound));
    let current = vault.read("Welcome.md").unwrap();
    fs::write(&path, current.original.clone()).unwrap();
    let mut dirty = current.clone();
    dirty.text.push('!');
    assert!(matches!(vault.reconcile(&dirty).unwrap(), Reload::Current));
}

#[test]
fn remembers_a_vault_path_without_writing_the_vault() {
    let (dir, _) = empty();
    let config = tempfile::tempdir().unwrap();
    assert!(cairn_linux::load_recent_vault(config.path()).is_none());
    cairn_linux::store_recent_vault(config.path(), dir.path()).unwrap();
    let stored = cairn_linux::load_recent_vault(config.path()).unwrap();
    assert_eq!(Path::new(&stored), dir.path());
    let mode = fs::metadata(cairn_linux::recent_vault_file(config.path()))
        .unwrap()
        .mode();
    assert_eq!(mode & 0o777, 0o600);
}

#[test]
fn clean_reload_takes_the_disk_version() {
    let (dir, vault) = empty();
    let note = vault.create("A.md", "one\n").unwrap();
    let path = file(dir.path(), "A.md");
    fs::write(&path, b"two\n").unwrap();
    let Reload::Updated(loaded) = vault.reconcile(&note).unwrap() else {
        panic!("a clean note should take the disk version");
    };
    assert_eq!(loaded.text, "two\n");
    assert_eq!(loaded.original, b"two\n");
    assert_eq!(fs::read(&path).unwrap(), b"two\n");
}
