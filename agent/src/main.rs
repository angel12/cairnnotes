mod mcp;
mod sync;

use cairn_agent::{
    Grant, Matches, Vault, model,
    retrieval::{Query, Retriever},
};
use clap::{Parser, Subcommand};
use std::{path::PathBuf, process::ExitCode};

/// Inspect saved Markdown and submit proposed changes for Mac review.
#[derive(Parser)]
struct Args {
    /// Local folder to expose instead of a headless replica.
    #[arg(long, conflicts_with = "replica")]
    vault: Option<PathBuf>,
    /// Dedicated headless replica directory containing the managed Vault.
    #[arg(long, conflicts_with = "grant")]
    replica: Option<PathBuf>,
    /// Mac-issued agent directory. Required to submit proposals.
    #[arg(long)]
    grant: Option<PathBuf>,
    /// Explicit directory for the verified offline embedding model.
    #[arg(long)]
    model_dir: Option<PathBuf>,
    /// Emit machine-readable results.
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Download and verify the local English embedding model. No vault required.
    InstallModel,
    /// Rank passages by meaning and keyword overlap.
    Retrieve {
        query: String,
        /// Maximum hits (1 to 20). All warnings are reported separately.
        #[arg(long, default_value_t = 5)]
        limit: usize,
    },
    /// Find notes similar to a saved note, excluding the source.
    Related {
        path: String,
        /// Maximum hits (1 to 20). All warnings are reported separately.
        #[arg(long, default_value_t = 5)]
        limit: usize,
    },
    /// Pull a private viewer replica. Redirect the device code into stdin.
    Sync {
        /// Poll for new snapshots every N seconds until stopped.
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        watch: Option<u64>,
    },
    /// List visible Markdown paths.
    List {
        #[command(flatten)]
        page: Page,
    },
    /// Read a vault-relative Markdown path including its extension.
    Read {
        path: String,
        /// Byte offset to start from, such as a previous next_offset.
        #[arg(long, default_value_t = 0)]
        offset: usize,
        /// Byte limit. Prints the rest by default. If the first UTF-8 character
        /// needs more bytes, prints that whole character.
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
        limit: Option<u64>,
    },
    /// Match a phrase in the path or body, ignoring case.
    Search {
        query: String,
        #[command(flatten)]
        page: Page,
    },
    /// List notes with unchecked tasks.
    Tasks {
        #[command(flatten)]
        page: Page,
    },
    /// List resolved outgoing notes.
    Links {
        path: String,
        #[command(flatten)]
        page: Page,
    },
    /// List notes linking to this note.
    Backlinks {
        path: String,
        #[command(flatten)]
        page: Page,
    },
    /// Submit a new note for review in the Mac app.
    ProposeCreate { path: String, text: String },
    /// Submit an exact suffix using a revision from read --json.
    ProposeAppend {
        path: String,
        revision: String,
        text: String,
    },
    /// Serve MCP tools over stdin and stdout.
    Mcp,
}

/// Paging for list commands. Lists every path by default.
#[derive(clap::Args)]
struct Page {
    /// Number of paths to skip, such as a previous next_offset.
    #[arg(long, default_value_t = 0)]
    offset: usize,
    /// Maximum paths to print.
    #[arg(long, value_parser = clap::value_parser!(u64).range(1..))]
    limit: Option<u64>,
}

impl Page {
    fn apply(&self, matches: Matches) -> std::io::Result<Matches> {
        matches.page(self.offset, self.limit.map(|n| n as usize))
    }
}

fn main() -> ExitCode {
    let args = Args::parse();
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            if args.json {
                eprintln!("{}", serde_json::json!({"error":error.to_string()}));
            } else {
                eprintln!("cairn: {error}");
            }
            ExitCode::FAILURE
        }
    }
}

fn run(args: &Args) -> Result<(), Box<dyn std::error::Error>> {
    if matches!(args.command, Command::InstallModel) {
        if args.vault.is_some() || args.replica.is_some() || args.grant.is_some() {
            return Err("install-model runs without a vault, replica or grant".into());
        }
        let dir = args
            .model_dir
            .clone()
            .or_else(model::default_directory)
            .ok_or("specify --model-dir")?;
        model::install(&dir)?;
        if args.json {
            println!("{}", serde_json::json!({"model_dir":dir}));
        } else {
            println!("Verified model at {}", dir.display());
        }
        return Ok(());
    }
    let replica = args.replica.is_some();
    if let Command::Sync { watch } = args.command {
        let root = args
            .replica
            .as_deref()
            .ok_or("sync requires --replica <directory>")?;
        // Show the whole chain, so local-change errors name the offending path.
        return sync::run(root, watch, args.json).map_err(|error| format!("{error:#}").into());
    }
    let root = args
        .replica
        .as_ref()
        .or(args.vault.as_ref())
        .ok_or("select --vault or --replica")?;
    let source = Vault::open(root)?;
    let grant = args
        .grant
        .as_deref()
        .map(|path| Grant::open(path, &source))
        .transpose()?;
    let mut retrieval = Retriever::new(args.model_dir.clone());
    if matches!(args.command, Command::Mcp) {
        return mcp::serve(source, grant, replica, retrieval);
    }
    let view = replica.then(|| source.replica_view()).transpose()?;
    let vault = view.as_ref().map_or(&source, |(_, snapshot)| snapshot);
    let fresh = view.as_ref().map(|(root, _)| sync::freshness(root));
    let result: Matches = match &args.command {
        Command::Retrieve { limit, .. } | Command::Related { limit, .. } => {
            let query = match &args.command {
                Command::Retrieve { query, .. } => Query::Text(query),
                Command::Related { path, .. } => Query::Related(path),
                _ => unreachable!(),
            };
            let results = retrieval.search(vault, query, *limit)?;
            if args.json {
                println!("{}", with_replica(&results, fresh.as_ref())?);
            } else {
                if results.mode == "keyword" {
                    eprintln!(
                        "Keyword ranking only. Run cairn install-model for semantic results."
                    );
                }
                for hit in results.hits {
                    println!(
                        "{}:{}-{}  {:.3}  {}\n{}\n",
                        hit.path,
                        hit.start_line,
                        hit.end_line,
                        hit.score,
                        hit.heading.as_deref().unwrap_or_default(),
                        hit.excerpt
                    );
                }
                for warning in results.warnings {
                    eprintln!("warning: {warning}");
                }
            }
            return Ok(());
        }
        Command::List { page } => page.apply(vault.list()?)?,
        Command::Search { query, page } => page.apply(vault.search(query)?)?,
        Command::Tasks { page } => page.apply(vault.open_tasks()?)?,
        Command::Links { path, page } => page.apply(vault.links(path)?)?,
        Command::Backlinks { path, page } => page.apply(vault.backlinks(path)?)?,
        Command::Read {
            path,
            offset,
            limit,
        } => {
            let note = vault.read(path)?.page(*offset, limit.map(|n| n as usize))?;
            if args.json {
                println!("{}", with_replica(&note, fresh.as_ref())?);
            } else {
                print!("{}", note.body);
                if let Some(next) = note.next_offset {
                    eprintln!("note: more of the note remains; continue with --offset {next}");
                }
            }
            return Ok(());
        }
        Command::ProposeCreate { path, text } | Command::ProposeAppend { path, text, .. } => {
            let grant = grant.ok_or("provide --grant from Cairn's AI Agents panel")?;
            let revision = match &args.command {
                Command::ProposeAppend { revision, .. } => Some(revision.as_str()),
                _ => None,
            };
            let receipt = grant.propose(vault, path, text, revision)?;
            if args.json {
                println!("{}", serde_json::to_string(&receipt)?);
            } else {
                println!("{} {}", receipt.id, receipt.status);
            }
            return Ok(());
        }
        Command::InstallModel | Command::Mcp | Command::Sync { .. } => unreachable!(),
    };
    if args.json {
        println!("{}", with_replica(&result, fresh.as_ref())?);
    } else {
        for path in result.paths {
            println!("{path}");
        }
        for warning in result.warnings {
            eprintln!("warning: {warning}");
        }
        if let Some(next) = result.next_offset {
            eprintln!("note: more paths remain; continue with --offset {next}");
        }
    }
    Ok(())
}

/// Add replica freshness to a JSON object result without changing its other fields.
fn with_replica(
    value: &impl serde::Serialize,
    replica: Option<&sync::Freshness>,
) -> serde_json::Result<String> {
    let mut value = serde_json::to_value(value)?;
    if let (Some(replica), Some(object)) = (replica, value.as_object_mut()) {
        object.insert("replica".into(), serde_json::to_value(replica)?);
    }
    serde_json::to_string(&value)
}
