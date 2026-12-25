# Phase 6 · Agent access

Cairn can expose one local vault or subfolder to Hermes and other MCP clients.
The agent can read saved Markdown and queue proposals while the Apple app is open or closed. Only the Mac app can approve changes.
Local MCP runs over standard input and output. To query a remote private share, set up a [headless viewer replica](headless.md).

## Try the fixture on macOS

From the repository root with Rust on your PATH, run the following commands.

```sh
cargo build --locked -p cairn-agent
target/debug/cairn --vault tests/fixtures/Vault search sunrise --json
target/debug/cairn --vault tests/fixtures/Vault links Welcome.md
target/debug/cairn --vault tests/fixtures/Vault read "Pack list.md"
```

The search finds `Welcome.md`. Its outgoing notes are `North/Camp.md` and
`Pack list.md`. The ambiguous `[[Camp]]` link does not select either copy of Camp.

## Connect Hermes

Build a stable executable with `cargo install --locked --path agent`. Check its
location with `command -v cairn`. Merge this entry into the existing
`mcp_servers` mapping in `~/.hermes/config.yaml`, replacing both absolute paths.
Start with a fixture or a dedicated folder of notes you are comfortable sharing.

```yaml
mcp_servers:
  cairn:
    command: "/Users/you/.cargo/bin/cairn"
    args: ["--vault", "/Users/you/Documents/Research", "mcp"]
```

Run `hermes mcp test cairn` and look for eight read tools. Start a fresh session and ask
“Which notes link to Welcome.md? Cite the paths and summarize what they say.”
For an optional local skill, copy [skills/cairn](../skills/cairn/SKILL.md) into
the active Hermes profile's skills directory. Other clients can launch the same command
and arguments over stdio. Each server process keeps its original directory open.
Restart it to select another folder.

## Phase 6C · Review changes on Mac

1. In Cairn, open a local vault and choose **Vault options → AI Agents**.
   Name the connection and choose the smallest folder the agent needs. Read access
   includes every eligible note under that folder. Enable **Propose new notes**,
   **Propose appends**, or both, then click **Grant access**.
2. Select the connection and click **Copy MCP arguments**. Replace the entire array
   after `args:` in the Hermes example with the copied array. It contains the exact
   scoped folder and a private `--grant` directory for this connection. Keep it local.
   Restart the client. Expect the eight read tools plus one tool per enabled proposal type.
3. Ask Hermes to propose a new note named `Meeting.md` with a short agenda. The
   response contains a request ID. The file does not exist yet. In **AI Agents**,
   select the connection and click **Refresh**. Check the destination and proposed
   text, then choose **Approve** or **Reject**. The Mac app reopens the vault
   after approval. An append adds the exact supplied suffix, including newlines.
4. Reopen **AI Agents** for the connection's activity. **Undo** restores the original
   bytes of an append or moves a newly created note to Cairn Trash. If the note has
   changed since approval, Cairn refuses undo. Undo later appends first.
5. **Revoke** disables subsequent tool calls using that grant, including in live
   sessions. Pending requests can no longer be approved. History and undo remain
   available. To change scope or permissions, revoke and issue a new grant.

Approval checks the reviewed request, folder identity, permission, drafts and current
file contents again. A conflicting save requires a fresh proposal. Close any unsaved
edits in other windows first. If an operation is interrupted, select **Check interrupted
change against disk**. Cairn compares the file with the before and after hashes and
updates the journal without replaying the edit. If neither matches, review the note
manually. Existing files cannot be replaced by a create request.

The copied MCP arguments identify a connection by its proposal inbox. Anyone who
can use that configuration can submit proposals under the same name. Give the CLI
read access to the selected folder and its policy file in `AgentGrants`, and write
access to its own inbox in `Agents`. Cairn and the CLI both read the policy outside
the inbox. Neither trusts a `grant.json` in the inbox. This separation does not
isolate processes with unrestricted access to the same macOS account.

On the first decision, Cairn flushes the request and status to `AgentDecisions`
before removing the proposal. If both copies remain, the decision wins and the
panel warns about the leftover copy. A missing inbox does not prevent undo.
If decision history is inaccessible, readable proposals remain visible, but
review requires restoring access to the journal. Protect the entire recovery
area in Application Support. Request text, including rejected and undone changes,
remains in plaintext on this Mac. Reads are not logged.

**Upgrading from a preview with inbox policies** — Finish any pending reviews or
undos and revoke old grants in the previous app before upgrading. Stop old MCP
servers, upgrade both the CLI and app, then create fresh connections and replace
the MCP arguments. Cairn leaves the previous files on disk. Older connections
and their history are unavailable in the new panel because inbox files cannot
establish trusted permissions or decision history. Archive obsolete inboxes
outside `Agents` after verifying the new connections to clear their warnings.

## Phase 6E · Semantic retrieval

Use `note_retrieve` when you remember the idea but not the exact words. For example,
the fixture query “morning near water” finds “Meet at sunrise by the lake” in
`Welcome.md` under “Trail journal” on line 6. Use `related_notes` to discover other
notes on the same topic, even without explicit links. For an exact phrase, use
`note_search` as before. This preview applies to the CLI and MCP. The Apple search
field retains its existing behavior.

### Set up the local model

Run this on the machine and under the account that launches the Cairn MCP server.

```sh
cargo install --locked --path agent
cairn install-model
cairn --vault tests/fixtures/Vault retrieve "morning near water" --limit 3 --json
cairn --vault tests/fixtures/Vault related Welcome.md
```

The explicit installer downloads approximately 31 MB from
[MinishLab's English Potion Base 8M model](https://huggingface.co/minishlab/potion-base-8M/tree/bf8b056651a2c21b8d2565580b8569da283cab23).
It checks the pinned file sizes and SHA-256 digests before installation and again
when loading. Inference uses [Model2Vec](https://github.com/MinishLab/model2vec-rs)
locally. Queries never trigger model downloads. An MCP client can still forward
results to its own model provider.

The default directory is `~/.cache/cairn/potion-base-8M-bf8b0566`. For offline
hosts, copy this directory privately or install into a new directory with
`cairn --model-dir /path/to/model install-model`. Put the same `--model-dir` and
absolute path before `mcp`, `retrieve` or `related`. Keep the model outside the vault.
Restart Hermes after upgrading the binary so it discovers both tools.

### Read and cite results

- `mode: hybrid` combines normalized vector similarity with keyword coverage and
  an exact phrase bonus. When no default model exists, `mode: keyword` uses lexical
  ranking only. Missing explicitly selected files or invalid checksums produce an
  error. Literal search continues working independently.
- `hits` contains the strongest passage per matching note, ordered by descending
  score with ties broken by path. The default limit is 5, with a range of 1–20.
  A score helps order candidates and is not a probability. Verify claims against
  `note_read` and check that its `revision` matches before citing the path, optional
  heading and one-based `start_line`–`end_line`. Check `warnings` for skipped reads.
- Passages split on blank lines and Markdown headings, with a 768-byte cap. Headings
  follow CommonMark, so lines in fenced or indented code and front matter never start
  a section.
  Long lines may yield several excerpts with the same line number. Related-note
  queries use the filename and up to 32 KiB of the source body and exclude the
  source. Empty notes have no passages. English is the intended model language.
- Every request scans the current saved notes within the existing grant or replica.
  An MCP process reuses up to 32,768 passage vectors in memory, keyed by content.
  It stores no note index on disk. Large vaults can take longer on the first query.

To run the optional integration test with a verified model, set
`CAIRN_TEST_MODEL_DIR` to its absolute directory and run
`cargo test -p cairn-agent real_model_retrieval_and_freshness -- --ignored`.
The standard suite runs without downloading model assets.

## Commands and tools

Run `cairn --vault <folder>` followed by a command. Add `--json` for structured
results. Path arguments are vault-relative paths including the extension. A path that
differs from a stored name only in case or Unicode normalisation, as `link_key` compares
names, selects that note, and results report the stored spelling. If several stored
names match, use the exact one.

| CLI | MCP tool | Result |
| --- | --- | --- |
| `list` | `note_list` | Visible Markdown paths |
| `search <query>` | `note_search` | Case-insensitive literal matches in paths or bodies |
| `retrieve <query>` | `note_retrieve` | Ranked passages with line numbers and revisions |
| `related <path>` | `related_notes` | Other notes similar to this source |
| `read <path>` | `note_read` | Saved Markdown with original line endings |
| `tasks` | `tasks_list` | Notes containing unchecked tasks |
| `links <path>` | `outgoing_links` | Unique resolved Markdown destinations |
| `backlinks <path>` | `backlinks` | Notes that link to the target |

Reads return `path`, `body`, a SHA-256 `revision` of the whole note, the byte `offset`
of `body`, the note's `size` in bytes, and the one-based `start_line` of `body`. Lists
return sorted `paths` and `warnings`.

### Paging

MCP limits the number of paths, ranked hits or note bytes per call. All paging
inputs are optional.

| Tools | `offset` | `limit` |
| --- | --- | --- |
| `note_read` | Byte offset, default 0. Must fall on a character boundary. | Bytes, default 65,536, at most 1,048,576 |
| `note_list`, `note_search`, `tasks_list`, `backlinks`, `outgoing_links` | Paths to skip, default 0 | Paths, default 200, from 1 to 1,000 |

A result includes `next_offset` only when more remains. Pass it as `offset` to continue.
A read page ends after a newline when one falls in the second half of the range.
If the first UTF-8 character needs more bytes than the limit, the CLI and MCP
return that whole character (up to four bytes) so the next offset advances.
Pages are computed per call, so a vault edited between calls can shift later pages.

Each MCP path page and each CLI path page with an explicit limit includes up to
50 warnings plus a count of any remaining warnings. Unpaged CLI path results
include all warnings. For `retrieve` and `related` in both interfaces, the limit
applies only to hits. Even one hit can come with many warnings from skipped notes.

The CLI accepts `--offset` and `--limit` on `read`, `list`, `search`, `tasks`, `links`
and `backlinks`. Without `--limit` it prints everything from the offset. When more
remains, `--json` output includes `next_offset` and plain output says so on stderr.
Supply `--grant <directory>` before the command to use a Mac-issued connection.
The CLI accepts `propose-create <path> <text>` and
`propose-append <path> <revision> <text>`. Their MCP equivalents are `propose_create`
and `propose_append`. Use existing parent folders and the revision from the latest
read. Both return a pending receipt. Approval, rejection, revocation, and undo are
available only in the Mac app.

Each connection may have at most 50 proposals, or 32 MiB of proposal files, awaiting
review. A proposal counts until Cairn records a decision for it in `AgentDecisions`.
A proposal identical to a pending one, with the same operation, path, text and revision,
is refused. Proposals record the stored spelling of existing folders and notes, and a
create is refused if a name that differs only in case or normalisation exists.

**Names.** Neither the CLI nor proposals accept a path component that starts or ends with
whitespace or contains a control or Unicode format (Cf) character, such as bidi controls
(U+202A–U+202E, U+2066–U+2069), zero-width spaces, soft hyphens or byte order marks.
A zero-width joiner or non-joiner (U+200D, U+200C) is accepted only between two visible
non-ASCII characters, where emoji sequences and Indic and Persian text need it. Listings
skip other such names with a warning. Cairn applies the same rule before approving a
proposal and shows a breaking path with its invisible characters escaped. Notes with such
names remain usable in the Apple app.

Check warnings before assuming results are complete. Failed CLI operations exit
with a nonzero status and write errors to stderr. Run `cargo test -p cairn-agent`
to exercise the API, CLI, path restrictions, and MCP handshake.

## Scope and limits

- The selected folder exposes all eligible notes to the client. A client may send
  their contents to its model provider. Separate shell or filesystem permissions
  remain independent of Cairn. Revocation applies only to that connection. A client
  with shell access could separately open the vault using the ungranted read-only CLI.
  Isolate clients at the OS level when stronger access control is required.
- The Unix implementation opens directory components relative to the selected
  directory and skips dot-prefixed names, symlinks, multiply linked files,
  names containing backslashes, and names that break the rule in **Names** above. Reads require UTF-8 Markdown up to 4 MiB.
  Unreadable notes can appear in listings. Searches report skipped reads.
- Requests see saved files, including subsequent external saves. There is no
  snapshot across files, draft access, background index, or Apple search-filter syntax.
  Backlinks read every note, but resolve each link only against notes with the
  target's file name. Selecting a subfolder limits link resolution
  to notes inside it. The Apple app still uses its existing Swift vault services.

## Delivery plan

| Stage | Scope | Status |
| --- | --- | --- |
| 6A | Rust vault API and JSON CLI | Read-only preview |
| 6B | Local MCP and Hermes skill | Eight read tools and local skill available |
| 6C | Per-agent grants, activity history, approval and rollback | Mac preview for create and append |
| 6D | [Headless encrypted sync](headless.md) for authorized devices | Private viewer preview with polling |
| 6E | Semantic retrieval and ranking | Local embeddings, ranked excerpts and related notes |

Run `./scripts/prepare.sh` and `./scripts/agent-review.sh` on Mac for a disposable
Swift and CLI test of grants, stale approvals, drafts, journal recovery, revocation
and undo. The full check script also runs this test. Agent replacement, move,
delete, unattended approval, and remote review remain outside this preview.
