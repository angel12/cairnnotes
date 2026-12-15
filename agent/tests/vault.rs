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

fn cli() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_cairn"));
    command.args(["--vault", ROOT]);
    command
}

#[test]
fn cli_json_and_errors() {
    let output = cli()
        .args(["search", "SUNRISE", "--json"])
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&output.stdout).unwrap(),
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
    let temp = tempfile::tempdir().unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let folder = temp.path().join("Agents").join(&id);
    fs::create_dir_all(&folder).unwrap();
    let policies = temp.path().join("AgentGrants");
    fs::create_dir(&policies).unwrap();
    let root = fs::metadata(ROOT).unwrap();
    let vault = Vault::open(Path::new(ROOT)).unwrap();
    let path = "Welcome.md";
    let note = vault.read(path).unwrap();
    for append in [false, true] {
        let policy = json!({"id":id,"device":root.dev(),"inode":root.ino(),"create":false,"append":append,"active":true});
        fs::write(policies.join(&id), policy.to_string()).unwrap();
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

fn retrieve(command: &mut Command, args: &[&str]) -> Value {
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
    fs::write(root.join("Bad.md"), [0xff]).unwrap();
    symlink(root.join("Journal.md"), root.join("Link.md")).unwrap();
    let result = retrieve(
        &mut cli(),
        &["retrieve", "CAFE\u{301} at sunrise", "--limit", "1"],
    );
    assert_eq!(result["mode"], "keyword");
    assert_eq!(result["warnings"].as_array().unwrap().len(), 1);
    let hits = result["hits"].as_array().unwrap();
    assert_eq!(hits.len(), 1);
    let hit = &hits[0];
    assert_eq!(hit["path"], "Journal.md");
    assert_eq!(hit["start_line"], 5);
    assert_eq!(hit["end_line"], 6);
    assert_eq!(hit["heading"], "Breakfast");
    assert_eq!(hit["excerpt"], "Café at sunrise.\r\nPack bags.");
    assert_eq!(
        hit["revision"],
        retrieve(&mut cli(), &["read", "Journal.md"])["revision"]
    );
    assert_eq!(
        retrieve(&mut cli(), &["retrieve", "Finish packing"])["hits"][0]["heading"],
        "Breakfast"
    );
    assert_eq!(
        retrieve(&mut cli(), &["related", "Journal.md"])["hits"][0]["path"],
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
    let long = retrieve(&mut cli(), &["retrieve", "banana"]);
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
