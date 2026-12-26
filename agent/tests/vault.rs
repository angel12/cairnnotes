use cairn_agent::Vault;
use serde_json::{Value, json};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::fs::{MetadataExt, symlink},
    path::Path,
    process::{Command, Stdio},
};

const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../tests/fixtures/Vault");

#[test]
fn saved_markdown_and_ambiguous_links() {
    let vault = Vault::open(Path::new(ROOT)).unwrap();
    assert_eq!(vault.list().unwrap().paths.len(), 5);
    assert_eq!(vault.search("CAFE\u{301}").unwrap().paths, ["Pack list.md"]);
    assert_eq!(vault.open_tasks().unwrap().paths, ["Pack list.md"]);
    assert_eq!(
        vault.links("Welcome.md").unwrap().paths,
        ["North/Camp.md", "Pack list.md"]
    );
    assert!(vault.backlinks("South/Camp.md").unwrap().paths.is_empty());
    assert_eq!(
        vault.backlinks("Welcome.md").unwrap().paths,
        ["North/Camp.md"]
    );
    assert_eq!(
        vault.read("North/Camp.md").unwrap().body,
        include_str!("../../tests/fixtures/Vault/North/Camp.md")
    );
}

#[test]
fn root_is_pinned_and_reads_cannot_escape() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("vault");
    fs::create_dir(&root).unwrap();
    let outside = temp.path().join("secret.md");
    fs::write(&outside, "secret").unwrap();
    symlink(&outside, root.join("alias.md")).unwrap();
    symlink(temp.path(), root.join("parent")).unwrap();
    fs::hard_link(&outside, root.join("hard.md")).unwrap();
    fs::write(root.join(".hidden.md"), "hidden").unwrap();
    fs::create_dir(root.join(".trash")).unwrap();
    fs::write(root.join(".trash/a.md"), "deleted").unwrap();
    fs::write(root.join("file.txt"), "text").unwrap();
    let vault = Vault::open(&root).unwrap();
    assert!(vault.list().unwrap().paths.is_empty());
    for invalid in [
        "../secret.md",
        "alias.md",
        "hard.md",
        "parent/secret.md",
        ".hidden.md",
        ".trash/a.md",
        "file.txt",
        outside.to_str().unwrap(),
    ] {
        assert!(vault.read(invalid).is_err(), "{invalid}");
    }
    fs::rename(&root, temp.path().join("original")).unwrap();
    symlink(temp.path(), &root).unwrap();
    assert!(Vault::open(&root).is_err());
    assert!(vault.read("secret.md").is_err());
    assert!(vault.list().unwrap().paths.is_empty());
}

#[test]
fn partial_results_and_external_edits() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let vault = Vault::open(root).unwrap();
    fs::write(root.join("invalid.md"), [0xff]).unwrap();
    fs::File::create(root.join("big.md"))
        .unwrap()
        .set_len(4 * 1024 * 1024 + 1)
        .unwrap();
    fs::write(root.join("Note.MD"), "first").unwrap();
    let result = vault.search("first").unwrap();
    assert_eq!(result.paths, ["Note.MD"]);
    assert_eq!(result.warnings.len(), 2);
    fs::write(root.join("Note.MD"), "second").unwrap();
    assert!(vault.search("first").unwrap().paths.is_empty());
    assert_eq!(vault.search("second").unwrap().paths, ["Note.MD"]);
}

#[test]
fn oversized_utf8_is_rejected_before_decoding_the_partial_character() {
    let temp = tempfile::tempdir().unwrap();
    let vault = Vault::open(temp.path()).unwrap();
    let mut body = "a".repeat(4 * 1024 * 1024);
    body.push('🌲');
    fs::write(temp.path().join("Big.md"), body).unwrap();
    assert_eq!(
        vault.read("Big.md").unwrap_err().to_string(),
        "note exceeds 4 MiB"
    );
    fs::write(temp.path().join("Bad.md"), [0xff]).unwrap();
    assert_eq!(
        vault.read("Bad.md").unwrap_err().kind(),
        std::io::ErrorKind::InvalidData
    );
}

#[test]
#[cfg_attr(
    target_os = "macos",
    ignore = "requires a case-sensitive temporary volume"
)]
fn exact_spelling_wins_over_multiple_folded_matches() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let names = ["Camp.md", "camp.md", "CAMP.md"];
    for name in names {
        fs::write(root.join(name), name).unwrap();
    }
    let vault = Vault::open(root).unwrap();
    for name in names {
        assert_eq!(vault.read(name).unwrap().body, name);
    }
    assert!(
        vault
            .read("CamP.md")
            .unwrap_err()
            .to_string()
            .contains("several names match")
    );
}

#[test]
fn tiny_pages_preserve_utf8_and_count_markdown_line_endings() {
    let temp = tempfile::tempdir().unwrap();
    let vault = Vault::open(temp.path()).unwrap();
    for ending in ["\n", "\r\n", "\r"] {
        let prefix = format!("first{ending}second{ending}");
        fs::write(temp.path().join("Note.md"), format!("{prefix}🌲!")).unwrap();
        let first = vault.read("Note.md").unwrap().page(0, Some(8)).unwrap();
        assert_eq!(first.body, format!("first{ending}"));
        if ending == "\r\n" {
            let cut = vault.read("Note.md").unwrap().page(0, Some(6)).unwrap();
            assert_eq!(cut.body, "first");
        }
        let page = vault
            .read("Note.md")
            .unwrap()
            .page(prefix.len(), Some(1))
            .unwrap();
        assert_eq!(page.body, "🌲");
        assert_eq!(page.start_line, 3);
        assert_eq!(page.next_offset, Some(prefix.len() + 4));
    }
}

fn cli() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_cairn"));
    command.args(["--vault", ROOT]);
    command
}

#[test]
fn cli_json_and_errors() {
    assert_eq!(
        cli_json(&mut cli(), &["search", "SUNRISE"]),
        json!({"paths":["Welcome.md"],"warnings":[]})
    );
    let output = cli()
        .args(["read", "../escape.md", "--json"])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    assert!(serde_json::from_slice::<Value>(&output.stderr).unwrap()["error"].is_string());
}

fn with_server(mut command: Command, test: impl FnOnce(&mut dyn FnMut(Value) -> Value)) {
    let mut child = command
        .arg("mcp")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut send = |message: Value| {
        writeln!(input, "{message}").unwrap();
        if message.get("id").is_none() {
            return Value::Null;
        }
        let mut line = String::new();
        output.read_line(&mut line).unwrap();
        let reply: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(reply["id"], message["id"]);
        assert!(reply["error"].is_null(), "{reply}");
        reply["result"].clone()
    };
    send(
        json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}),
    );
    send(json!({"jsonrpc":"2.0","method":"notifications/initialized"}));
    test(&mut send);
    drop(input);
    assert!(child.wait().unwrap().success());
}

#[test]
fn mcp_exposes_only_read_tools() {
    with_server(cli(), |send| {
        let info = send(json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}));
        let mut names: Vec<_> = info["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|tool| tool["name"].as_str().unwrap())
            .collect();
        names.sort();
        assert_eq!(
            names,
            [
                "backlinks",
                "note_list",
                "note_read",
                "note_retrieve",
                "note_search",
                "outgoing_links",
                "related_notes",
                "tasks_list"
            ]
        );
        let denied = send(
            json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"note_read","arguments":{"path":"../outside.md"}}}),
        );
        assert_eq!(denied["isError"], true);
        let result = send(
            json!({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"note_search","arguments":{"query":"sunrise"}}}),
        );
        assert_eq!(result["structuredContent"]["paths"], json!(["Welcome.md"]));
    });
}

#[test]
fn scoped_grant_and_live_revocation() {
    let temp = tempfile::tempdir().unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let folder = temp.path().join("Agents").join(&id);
    fs::create_dir_all(&folder).unwrap();
    let policies = temp.path().join("AgentGrants");
    fs::create_dir(&policies).unwrap();
    let root = fs::metadata(ROOT).unwrap();
    let write_policy = |active: bool| {
        let policy = json!({"id":id,"device":root.dev(),"inode":root.ino(),"create":true,"append":false,"active":active});
        fs::write(policies.join(&id), policy.to_string()).unwrap();
    };
    write_policy(true);
    // A stale inbox policy cannot restore access after revocation.
    fs::copy(policies.join(&id), folder.join("grant.json")).unwrap();
    let other = Vault::open(temp.path()).unwrap();
    assert!(cairn_agent::Grant::open(&folder, &other).is_err());
    let mut command = cli();
    command.arg("--grant").arg(&folder);
    with_server(command, |send| {
        let info = send(json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}));
        let tools = info["tools"].as_array().unwrap();
        assert_eq!(tools.len(), 9);
        assert!(tools.iter().any(|tool| tool["name"] == "propose_create"));
        assert!(!tools.iter().any(|tool| tool["name"] == "propose_append"));
        let propose = |path: &str| json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"propose_create","arguments":{"path":path,"text":"Hello"}}});
        for path in [
            "../Outside.md",
            ".obsidian/Note.md",
            "Welcome.md",
            "Flag.png",
            "Missing/New.md",
        ] {
            assert_eq!(send(propose(path))["isError"], true);
        }
        let response = send(propose("New.md"));
        let request = response["structuredContent"]["id"].as_str().unwrap();
        assert!(folder.join(format!("{request}.request")).is_file());
        assert!(!Path::new(ROOT).join("New.md").exists());
        write_policy(false);
        let denied = send(
            json!({"jsonrpc":"2.0","id":29,"method":"tools/call","params":{"name":"note_retrieve","arguments":{"query":"sunrise"}}}),
        );
        assert_eq!(denied["isError"], true);
        assert_eq!(send(propose("More.md"))["isError"], true);
        assert_eq!(
            send(
                json!({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"note_read","arguments":{"path":"Welcome.md"}}})
            )["isError"],
            true
        );
        assert_eq!(fs::read_dir(&folder).unwrap().count(), 2);
    });
}

#[test]
fn append_requires_fresh_revision_and_permission() {
    let vault = Vault::open(Path::new(ROOT)).unwrap();
    let path = "Welcome.md";
    let note = vault.read(path).unwrap();
    for append in [false, true] {
        let (_state, folder) = grant_for(Path::new(ROOT), false, append);
        let grant = cairn_agent::Grant::open(&folder, &vault).unwrap();
        assert!(grant.propose(&vault, "New.md", "x", None).is_err());
        assert!(grant.propose(&vault, path, "x", Some("stale")).is_err());
        assert_eq!(
            grant
                .propose(&vault, path, "x", Some(&note.revision))
                .is_ok(),
            append
        );
        assert_eq!(vault.read(path).unwrap().body, note.body);
    }
}

fn cli_json(command: &mut Command, args: &[&str]) -> Value {
    let result = command.args(args).arg("--json").output().unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    serde_json::from_slice(&result.stdout).unwrap()
}

#[test]
fn offline_ranked_passages_with_locations_and_limits() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let cli = || {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_cairn"));
        cmd.env("HOME", root).arg("--vault").arg(root);
        cmd
    };
    let text = "# Journal\r\n\r\n## Breakfast\r\n\r\nCafé at sunrise.\r\nPack bags.\r\n\r\n\x60\x60\x60\r\n# Ignore this heading\r\n\x60\x60\x60\r\n\r\nFinish packing.";
    fs::write(root.join("Journal.md"), text).unwrap();
    fs::write(root.join("Other.md"), "Sunrise").unwrap();
    fs::write(root.join(".private.md"), "Café at sunrise").unwrap();
    for i in 0..52 {
        fs::write(root.join(format!("Bad{i}.md")), [0xff]).unwrap();
    }
    symlink(root.join("Journal.md"), root.join("Link.md")).unwrap();
    let result = cli_json(
        &mut cli(),
        &["retrieve", "CAFE\u{301} at sunrise", "--limit", "1"],
    );
    assert_eq!(result["mode"], "keyword");
    assert_eq!(result["warnings"].as_array().unwrap().len(), 52);
    let page = cli_json(&mut cli(), &["search", "sunrise", "--limit", "1"]);
    let warnings = page["warnings"].as_array().unwrap();
    assert_eq!(warnings.len(), 51);
    assert_eq!(warnings[50], "and 2 more warnings");
    let hits = result["hits"].as_array().unwrap();
    assert_eq!(hits.len(), 1);
    let hit = &hits[0];
    assert_eq!(hit["path"], "Journal.md");
    assert_eq!(hit["start_line"], 5);
    assert_eq!(hit["end_line"], 6);
    assert_eq!(hit["heading"], "Breakfast");
    assert_eq!(hit["excerpt"], "Café at sunrise.\r\nPack bags.");
    assert!(hit["revision"].as_str().is_some_and(|s| !s.is_empty()));
    assert_eq!(
        hit["revision"],
        cli_json(&mut cli(), &["read", "Journal.md"])["revision"]
    );
    assert_eq!(
        cli_json(&mut cli(), &["retrieve", "Finish packing"])["hits"][0]["heading"],
        "Breakfast"
    );
    assert_eq!(
        cli_json(&mut cli(), &["related", "Journal.md"])["hits"][0]["path"],
        "Other.md"
    );
    for args in [
        vec!["retrieve", " "],
        vec!["retrieve", "sun", "--limit", "0"],
        vec!["retrieve", "sun", "--limit", "21"],
        vec!["related", "../Journal.md"],
        vec!["related", ".private.md"],
    ] {
        assert!(!cli().args(args).output().unwrap().status.success());
    }
    fs::write(
        root.join("Long.md"),
        format!("{} banana 🍌", "🌲".repeat(600)),
    )
    .unwrap();
    let long = cli_json(&mut cli(), &["retrieve", "banana"]);
    assert_eq!(long["hits"][0]["start_line"], 1);
    assert!(long["hits"][0]["excerpt"].as_str().unwrap().contains("🍌"));
    assert_eq!(fs::read_to_string(root.join("Journal.md")).unwrap(), text);
}

#[test]
fn invalid_model_never_silently_downgrades() {
    let temp = tempfile::tempdir().unwrap();
    fs::write(temp.path().join("tokenizer.json"), "modified").unwrap();
    let output = cli()
        .arg("--model-dir")
        .arg(temp.path())
        .args(["retrieve", "sunrise"])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("checksum"));
}

#[test]
#[ignore = "Set CAIRN_TEST_MODEL_DIR to the verified local model directory"]
fn real_model_retrieval_and_freshness() {
    let model = std::env::var_os("CAIRN_TEST_MODEL_DIR").unwrap();
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let errands = root.join("Errands.md");
    let repairs = root.join("Repairs.md");
    fs::write(
        &errands,
        "The car needs new tires, an oil change and an engine inspection.",
    )
    .unwrap();
    fs::write(
        &repairs,
        "A mechanic replaced the brakes and transmission on the truck.",
    )
    .unwrap();
    fs::write(
        root.join("Dinner.md"),
        "Bread flour and yeast make a crisp pizza crust.",
    )
    .unwrap();
    fs::write(root.join(".private.md"), "automobile maintenance").unwrap();
    assert!(
        Vault::open(root)
            .unwrap()
            .search("automobile maintenance")
            .unwrap()
            .paths
            .is_empty()
    );
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_cairn"));
    cmd.arg("--vault").arg(root).arg("--model-dir").arg(model);
    with_server(cmd, |send| {
        let query = json!({"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"note_retrieve","arguments":{"query":"automobile maintenance","limit":2}}});
        let result = send(query.clone());
        let results = &result["structuredContent"];
        assert_eq!(results["mode"], "hybrid");
        assert_eq!(results["hits"][0]["path"], "Errands.md");
        assert_eq!(results["hits"][1]["path"], "Repairs.md");
        let related = send(
            json!({"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"related_notes","arguments":{"path":"Errands.md"}}}),
        );
        assert_eq!(
            related["structuredContent"]["hits"][0]["path"],
            "Repairs.md"
        );
        fs::write(&errands, "An evening at the opera.").unwrap();
        fs::remove_file(&repairs).unwrap();
        let changed = send(query);
        assert_eq!(changed["structuredContent"]["hits"], json!([]));
    });
}

/// A Mac-issued grant for `root`, as the AI Agents panel writes it.
fn grant_for(root: &Path, create: bool, append: bool) -> (tempfile::TempDir, std::path::PathBuf) {
    let state = tempfile::tempdir().unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let folder = state.path().join("Agents").join(&id);
    fs::create_dir_all(&folder).unwrap();
    fs::create_dir_all(state.path().join("AgentDecisions").join(&id)).unwrap();
    let policies = state.path().join("AgentGrants");
    fs::create_dir(&policies).unwrap();
    let meta = fs::metadata(root).unwrap();
    let policy = json!({"id":id,"device":meta.dev(),"inode":meta.ino(),"create":create,"append":append,"active":true});
    fs::write(policies.join(&id), policy.to_string()).unwrap();
    (state, folder)
}

fn requests(folder: &Path) -> Vec<Value> {
    let mut found: Vec<Value> = fs::read_dir(folder)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "request"))
        .map(|path| serde_json::from_slice(&fs::read(path).unwrap()).unwrap())
        .collect();
    found.sort_by_key(|request| request["path"].as_str().unwrap().to_owned());
    found
}

#[test]
fn requested_paths_resolve_to_the_listed_spelling() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    fs::create_dir(root.join("Folder")).unwrap();
    fs::write(root.join("Folder/Welcome.md"), "hello").unwrap();
    fs::write(root.join("Café.md"), "[[welcome]] [[Folder/Welcome]]").unwrap();
    fs::write(root.join("Other.md"), "[[folder/welcome.md]]").unwrap();
    let vault = Vault::open(root).unwrap();
    let note = vault.read("folder/WELCOME.md").unwrap();
    assert_eq!(note.path, "Folder/Welcome.md");
    assert_eq!(vault.read("Cafe\u{301}.md").unwrap().path, "Café.md");
    assert_eq!(vault.canonical("CAFÉ.md").unwrap(), "Café.md");
    assert_eq!(
        vault.backlinks("folder/welcome.md").unwrap().paths,
        ["Café.md", "Other.md"]
    );
    assert_eq!(
        vault.links("cafe\u{301}.md").unwrap().paths,
        ["Folder/Welcome.md"]
    );
    assert_eq!(
        vault.read("Missing.md").unwrap_err().kind(),
        std::io::ErrorKind::NotFound
    );
    let output = Command::new(env!("CARGO_BIN_EXE_cairn"))
        .arg("--vault")
        .arg(root)
        .args(["related", "other.md", "--json"])
        .env("HOME", root)
        .output()
        .unwrap();
    assert!(output.status.success());

    // Proposals record the stored spelling and refuse names that differ only in case.
    let (_state, folder) = grant_for(root, true, true);
    let grant = cairn_agent::Grant::open(&folder, &vault).unwrap();
    let error = grant.propose(&vault, "folder/welcome.md", "x", None);
    assert!(error.unwrap_err().to_string().contains("exists"));
    grant.propose(&vault, "folder/New.md", "x", None).unwrap();
    grant
        .propose(&vault, "FOLDER/welcome.md", "!", Some(&note.revision))
        .unwrap();
    let queued = requests(&folder);
    assert_eq!(queued[0]["path"], "Folder/New.md");
    assert_eq!(queued[1]["path"], "Folder/Welcome.md");
    assert_eq!(queued[1]["operation"], "append");
}

#[test]
fn names_with_invisible_characters_are_neither_listed_nor_proposed() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    fs::create_dir(root.join("Plain")).unwrap();
    let family = "👨\u{200D}👩\u{200D}👧.md";
    let persian = "می\u{200C}خواهم.md";
    let heart = "\u{2764}\u{FE0F}\u{200D}\u{1F525}.md";
    for name in [family, persian, heart, "Plain.md"] {
        fs::write(root.join(name), "ok").unwrap();
    }
    for name in [
        "\u{202E}dm.txt.md",
        "Zero\u{200B}width.md",
        "\u{200C}Lead.md",
        "Tail\u{200D}.md",
        " Space.md",
    ] {
        fs::write(root.join(name), "hidden").unwrap();
    }
    fs::create_dir(root.join("Trailing ")).unwrap();
    fs::write(root.join("Trailing /Note.md"), "hidden").unwrap();
    fs::create_dir(root.join(".trash")).unwrap();
    fs::write(root.join(".trash/a.md"), "deleted").unwrap();
    let vault = Vault::open(root).unwrap();
    let listed = vault.list().unwrap();
    let mut expected = vec![family, persian, heart, "Plain.md"];
    expected.sort();
    assert_eq!(listed.paths, expected);
    assert_eq!(listed.warnings.len(), 6, "{:?}", listed.warnings);
    assert!(listed.warnings.iter().all(|w| !w.contains('\u{202E}')));
    for path in [
        "\u{200C}.trash/a.md",
        "\u{FEFF}.trash/a.md",
        "Zero\u{200B}width.md",
        "Trailing /Note.md",
        " Space.md",
    ] {
        assert!(vault.read(path).is_err(), "{path:?}");
    }
    assert_eq!(vault.read(family).unwrap().body, "ok");

    let (_state, folder) = grant_for(root, true, false);
    let grant = cairn_agent::Grant::open(&folder, &vault).unwrap();
    for path in [
        "Invoice\u{202E}dm.exe.md",
        "New\u{2066}.md",
        "\u{200D}New.md",
        "New\u{00AD}.md",
        "Readme\u{FE0F}.md",
        "\u{FE0F}Readme.md",
        "A\u{2028}B.md",
        "A\u{034F}B.md",
        "Plain/ Sub.md",
        "New.md ",
        "Tab\t.md",
    ] {
        assert!(grant.propose(&vault, path, "x", None).is_err(), "{path:?}");
    }
    grant
        .propose(&vault, "👩\u{200D}🚀 Notes.md", "x", None)
        .unwrap();
}

#[test]
fn pending_proposals_are_capped_and_deduplicated() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    fs::write(root.join("Note.md"), "body").unwrap();
    let vault = Vault::open(root).unwrap();
    let (state, folder) = grant_for(root, true, true);
    let grant = cairn_agent::Grant::open(&folder, &vault).unwrap();
    let revision = vault.read("Note.md").unwrap().revision;

    grant
        .propose(&vault, "Note.md", "more", Some(&revision))
        .unwrap();
    let duplicate = grant
        .propose(&vault, "note.md", "more", Some(&revision))
        .unwrap_err();
    assert!(duplicate.to_string().contains("identical"), "{duplicate}");
    grant
        .propose(&vault, "Note.md", "other", Some(&revision))
        .unwrap();
    for i in 2..cairn_agent::MAX_PENDING {
        grant
            .propose(&vault, &format!("New {i}.md"), "x", None)
            .unwrap();
    }
    let full = grant.propose(&vault, "One more.md", "x", None).unwrap_err();
    assert!(
        full.to_string().contains("review pending proposals"),
        "{full}"
    );

    // A decision recorded by Cairn frees the slot even if the inbox copy remains.
    let name = fs::read_dir(&folder)
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .find(|name| name.to_string_lossy().ends_with(".request"))
        .unwrap();
    let id = folder.file_name().unwrap();
    fs::write(
        state.path().join("AgentDecisions").join(id).join(&name),
        "{}",
    )
    .unwrap();
    grant.propose(&vault, "One more.md", "x", None).unwrap();
    assert!(grant.propose(&vault, "Another.md", "x", None).is_err());
    fs::remove_file(folder.join(&name)).unwrap();
    assert!(grant.propose(&vault, "Another.md", "x", None).is_err());
}

#[test]
fn pending_proposal_bytes_are_capped() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let vault = Vault::open(root).unwrap();
    let (_state, folder) = grant_for(root, true, false);
    let grant = cairn_agent::Grant::open(&folder, &vault).unwrap();
    let text = "x".repeat(4 * 1024 * 1024);
    let mut accepted = 0;
    let error = loop {
        match grant.propose(&vault, &format!("Big {accepted}.md"), &text, None) {
            Ok(_) => accepted += 1,
            Err(error) => break error,
        }
    };
    assert_eq!(accepted, 7);
    assert!(error.to_string().contains("32 MiB"), "{error}");
    let total: u64 = fs::read_dir(&folder)
        .unwrap()
        .map(|entry| entry.unwrap().metadata().unwrap().len())
        .sum();
    assert!(total <= cairn_agent::MAX_PENDING_BYTES);
}

#[test]
fn backlinks_match_resolving_against_every_path() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let notes = [
        ("A/Camp.md", "[[Camp]] [[../B/camp]] [[/C/Deep/Camp.md]]"),
        ("B/camp.md", "[[A/Camp]] [[Camp]] [[#Top]]"),
        ("C/Deep/Camp.md", "[[Deep/Camp]] [[Trip]]"),
        (
            "Trip.md",
            "[[trip]] [[C/Deep/Camp]] [Rel](A/Camp.md) [[Missing]]",
        ),
        ("Solo.md", "[[Camp]] [[B/Camp]] [[Trip#Day 1]]"),
    ];
    for (path, body) in notes {
        let path = root.join(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, body).unwrap();
    }
    let vault = Vault::open(root).unwrap();
    let paths = vault.list().unwrap().paths;
    assert_eq!(paths.len(), notes.len());
    for target in &paths {
        let expected: Vec<_> = notes
            .iter()
            .map(|(source, _)| source.to_string())
            .filter(|source| {
                cairn::note_links(&vault.read(source).unwrap().body)
                    .iter()
                    .any(|link| {
                        cairn::resolve(&paths, source, &link.target).as_ref() == Some(target)
                    })
            })
            .collect::<std::collections::BTreeSet<_>>()
            .into_iter()
            .collect();
        assert_eq!(vault.backlinks(target).unwrap().paths, expected, "{target}");
    }
}

#[test]
fn list_tools_and_reads_are_paged() {
    with_server(cli(), |send| {
        let call = |id: u64, name: &str, arguments: Value| json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":name,"arguments":arguments}});
        let all = send(
            json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"note_list"}}),
        );
        let all = all["structuredContent"]["paths"]
            .as_array()
            .unwrap()
            .clone();
        assert_eq!(all.len(), 5);
        let first = &send(call(3, "note_list", json!({"limit":2})))["structuredContent"];
        assert_eq!(first["paths"], json!(all[..2]));
        assert_eq!(first["next_offset"], 2);
        let last = &send(call(4, "note_list", json!({"offset":4,"limit":2})))["structuredContent"];
        assert_eq!(last["paths"], json!(all[4..]));
        assert!(last.get("next_offset").is_none());
        for arguments in [
            json!({"limit":0}),
            json!({"limit":1001}),
            json!({"offset":6}),
        ] {
            assert_eq!(send(call(5, "note_list", arguments))["isError"], true);
        }
        let tasks = &send(call(6, "tasks_list", json!({"limit":1})))["structuredContent"];
        assert_eq!(tasks["paths"], json!(["Pack list.md"]));
        let search =
            &send(call(7, "note_search", json!({"query":"a","limit":1})))["structuredContent"];
        assert_eq!(search["next_offset"], 1);
        let links = &send(call(
            8,
            "outgoing_links",
            json!({"path":"Welcome.md","offset":1}),
        ))["structuredContent"];
        assert_eq!(links["paths"], json!(["Pack list.md"]));
        let backlinks = &send(call(9, "backlinks", json!({"path":"welcome.md","limit":1})))["structuredContent"];
        assert_eq!(backlinks["paths"], json!(["North/Camp.md"]));

        let whole = include_str!("../../tests/fixtures/Vault/Welcome.md");
        let full = &send(call(10, "note_read", json!({"path":"Welcome.md"})))["structuredContent"];
        assert_eq!(full["body"], whole);
        assert_eq!(full["size"], whole.len());
        assert!(full.get("next_offset").is_none());
        let mut body = String::new();
        let mut offset = 0;
        let mut pages = 0;
        loop {
            let page = &send(call(
                11,
                "note_read",
                json!({"path":"Welcome.md","offset":offset,"limit":40}),
            ))["structuredContent"];
            assert_eq!(page["revision"], full["revision"]);
            assert_eq!(page["offset"], offset);
            let text = page["body"].as_str().unwrap();
            assert!(text.len() <= 40);
            assert_eq!(
                page["start_line"],
                whole[..offset].matches('\n').count() + 1
            );
            body.push_str(text);
            pages += 1;
            match page.get("next_offset") {
                Some(next) => offset = next.as_u64().unwrap() as usize,
                None => break,
            }
        }
        assert_eq!(body, whole);
        assert!(pages > 3);
        for arguments in [
            json!({"path":"Welcome.md","limit":0}),
            json!({"path":"Welcome.md","limit":1048577}),
            json!({"path":"Welcome.md","offset":whole.len() + 1}),
            // Inside the multibyte mountain emoji.
            json!({"path":"Welcome.md","offset":whole.find('🏔').unwrap() + 1}),
        ] {
            assert_eq!(send(call(12, "note_read", arguments))["isError"], true);
        }
    });
    let page = cli_json(&mut cli(), &["list", "--limit", "2"]);
    assert_eq!(page["next_offset"], 2);
    assert_eq!(page["paths"].as_array().unwrap().len(), 2);
    let page = cli_json(
        &mut cli(),
        &["read", "Welcome.md", "--offset", "4", "--limit", "3"],
    );
    assert_eq!(page["body"], "tag");
    assert_eq!(page["next_offset"], 7);
}

#[test]
fn propose_append_over_mcp() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    fs::write(root.join("Log.md"), "first\n").unwrap();
    let (_state, folder) = grant_for(root, false, true);
    let mut command = Command::new(env!("CARGO_BIN_EXE_cairn"));
    command.arg("--vault").arg(root).arg("--grant").arg(&folder);
    with_server(command, |send| {
        let info = send(json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}));
        let tools = info["tools"].as_array().unwrap();
        assert!(tools.iter().any(|tool| tool["name"] == "propose_append"));
        assert!(!tools.iter().any(|tool| tool["name"] == "propose_create"));
        let read = send(
            json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"note_read","arguments":{"path":"log.md"}}}),
        );
        let revision = read["structuredContent"]["revision"].as_str().unwrap();
        let append = |id: u64, revision: &str, text: &str| json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":"propose_append","arguments":{"path":"log.md","revision":revision,"text":text}}});
        assert_eq!(send(append(4, "stale", "second\n"))["isError"], true);
        let receipt = send(append(5, revision, "second\n"));
        let id = receipt["structuredContent"]["id"].as_str().unwrap();
        assert_eq!(send(append(6, revision, "second\n"))["isError"], true);
        let queued = requests(&folder);
        assert_eq!(queued.len(), 1);
        assert_eq!(
            queued[0],
            json!({"id":id,"operation":"append","path":"Log.md","text":"second\n","revision":revision})
        );
    });
    assert_eq!(fs::read_to_string(root.join("Log.md")).unwrap(), "first\n");
}
