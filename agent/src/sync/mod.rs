//! Pull-only private replicas. Pairing material is supplied through stdin and never persisted.
mod archive;
mod replica;

use anyhow::{Context, Result, anyhow, bail, ensure};
use archive::Archive;
use base64::prelude::*;
use reqwest::{StatusCode, Url, blocking::Client, redirect::Policy};
use rustix::fs::{Mode, OFlags, openat};
use serde::{Deserialize, Serialize};
use std::{
    fmt,
    fs::{self, File},
    io::{self, IsTerminal, Read, Write},
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

const MAX_ENVELOPE: usize = 1024 * 1024;
/// Hidden, so `restore` skips it: when sync last reached the end of server history.
const PULLED: &str = ".pulled";
/// Longest wait between `--watch` retries, unless the poll interval is longer.
const MAX_BACKOFF: u64 = 15 * 60;

/// A failure the network or server may recover from. `--watch` retries these.
#[derive(Debug)]
struct Transient(String);

impl fmt::Display for Transient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Transient {}

fn transient(message: impl fmt::Display) -> anyhow::Error {
    Transient(message.to_string()).into()
}

/// Seconds to wait before retry number `failures` (from 1), doubling up to a cap.
fn backoff(interval: u64, failures: u32) -> u64 {
    let factor = 1u64
        .checked_shl(failures.saturating_sub(1))
        .unwrap_or(u64::MAX);
    interval
        .saturating_mul(factor)
        .min(interval.max(MAX_BACKOFF))
}

#[derive(Serialize, Deserialize)]
struct Pulled {
    at: u64,
    snapshot: Option<Uuid>,
    rejected: Option<Uuid>,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs())
}

fn record(cache: &Path, pulled: &Pulled) -> Result<()> {
    let mut temp = tempfile::Builder::new()
        .prefix(".pulled-")
        .tempfile_in(cache)?;
    serde_json::to_writer(&mut temp, pulled)?;
    temp.as_file().sync_all()?;
    temp.persist(cache.join(PULLED))?;
    File::open(cache)?.sync_all()?;
    Ok(())
}

/// How current a replica read is. Fields are null when sync has not recorded them.
#[derive(Serialize, schemars::JsonSchema)]
pub struct Freshness {
    /// Snapshot UUID the result was read from.
    pub snapshot: Option<String>,
    /// Unix seconds when sync last reached the end of the server's history.
    pub last_pull: Option<u64>,
    /// Seconds since last_pull. A large value means the notes may be out of date.
    pub age_seconds: Option<u64>,
    /// Newer snapshot that sync skipped because its paths conflict on disk.
    pub rejected_snapshot: Option<String>,
}

fn read_small(dir: &File, path: &str) -> Option<String> {
    const READ: OFlags = OFlags::RDONLY
        .union(OFlags::NOFOLLOW)
        .union(OFlags::CLOEXEC)
        .union(OFlags::NONBLOCK);
    let (folder, name) = path.split_once('/')?;
    let folder = openat(dir, folder, READ | OFlags::DIRECTORY, Mode::empty()).ok()?;
    let file = File::from(openat(&folder, name, READ, Mode::empty()).ok()?);
    if !file.metadata().ok()?.is_file() {
        return None;
    }
    let mut text = String::new();
    file.take(4096).read_to_string(&mut text).ok()?;
    Some(text)
}

/// Read the installed snapshot and last pull of a replica root pinned by `replica_view`.
pub fn freshness(root: &File) -> Freshness {
    let snapshot = read_small(root, &format!("Vault/{}", replica::MARKER))
        .and_then(|text| Uuid::parse_str(text.trim()).ok());
    let pulled = read_small(root, &format!(".cairn/{PULLED}"))
        .and_then(|text| serde_json::from_str::<Pulled>(&text).ok());
    Freshness {
        snapshot: snapshot.map(|id| id.to_string()),
        last_pull: pulled.as_ref().map(|pulled| pulled.at),
        age_seconds: pulled
            .as_ref()
            .map(|pulled| now().saturating_sub(pulled.at)),
        rejected_snapshot: pulled
            .and_then(|pulled| pulled.rejected)
            .map(|id| id.to_string()),
    }
}

fn valid_id(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Pair {
    server: String,
    token: String,
    key: String,
    share: String,
}

impl Pair {
    fn read() -> Result<Self> {
        ensure!(
            !io::stdin().is_terminal(),
            "redirect a private viewer pairing code into stdin"
        );
        let mut code = String::new();
        io::stdin().take(16385).read_to_string(&mut code)?;
        ensure!(code.len() <= 16384, "pairing code too long");
        let pair = BASE64_STANDARD
            .decode(code.trim())
            .ok()
            .and_then(|data| serde_json::from_slice::<Self>(&data).ok())
            .context("expected a private device pairing code, not a shared-folder invitation")?;
        Ok(pair)
    }

    fn endpoint(&self) -> Result<Url> {
        ensure!(
            valid_id(&self.share)
                && self.token.len() == 64
                && self.token.bytes().all(|c| c.is_ascii_hexdigit()),
            "invalid device credentials"
        );
        let mut url = Url::parse(&self.server).map_err(|_| anyhow::anyhow!("invalid sync URL"))?;
        ensure!(
            url.has_host()
                && url.username().is_empty()
                && url.password().is_none()
                && url.query().is_none()
                && url.fragment().is_none()
                && url.port() != Some(0)
                && (url.scheme() == "https"
                    || (url.scheme() == "http" && url.host_str() == Some("127.0.0.1"))),
            "use HTTPS or loopback HTTP"
        );
        url.path_segments_mut()
            .map_err(|_| anyhow::anyhow!("invalid server URL"))?
            .pop_if_empty()
            .extend(["v1", "shares", &self.share, "next", ""]);
        Ok(url)
    }
}

fn restore(cache: &Path, archive: &mut Archive) -> Result<()> {
    let mut files = fs::read_dir(cache)?.collect::<io::Result<Vec<_>>>()?;
    files.sort_by_key(|file| file.file_name());
    for entry in files {
        let name = entry.file_name();
        let name = name.to_str().context("invalid cache filename")?;
        if name.starts_with('.') {
            continue;
        }
        let (number, id) = name.split_once('-').context("invalid cache entry")?;
        ensure!(
            entry.file_type()?.is_file() && number == format!("{:012}", archive.sequence() + 1),
            "missing encrypted history"
        );
        let mut data = Vec::new();
        File::open(entry.path())?
            .take(MAX_ENVELOPE as u64 + 1)
            .read_to_end(&mut data)?;
        archive.ingest(id, &data, || Ok(()))?;
    }
    Ok(())
}

fn pull(
    client: &Client,
    endpoint: &Url,
    token: &str,
    cache: &Path,
    archive: &mut Archive,
    viewer_confirmed: &mut bool,
) -> Result<()> {
    loop {
        let url = endpoint.join(&archive.cursor)?;
        let response = client.get(url).bearer_auth(token).send().map_err(|error| {
            if error.is_timeout() || error.is_connect() || error.is_request() {
                transient(format!("cannot reach sync server: {error}"))
            } else {
                anyhow!(error).context("cannot reach sync server")
            }
        })?;
        match response.status() {
            StatusCode::OK | StatusCode::NO_CONTENT => (),
            StatusCode::CONFLICT => bail!(
                "server lost the saved cursor, preserve the replica and verify server history"
            ),
            StatusCode::FORBIDDEN | StatusCode::UNAUTHORIZED => bail!("device denied or revoked"),
            status
                if status.is_server_error()
                    || status == StatusCode::TOO_MANY_REQUESTS
                    || status == StatusCode::REQUEST_TIMEOUT =>
            {
                return Err(transient(format!("sync server unavailable ({status})")));
            }
            status => bail!("unexpected sync response {status}"),
        }
        ensure!(
            response
                .headers()
                .get("x-cairn-role")
                .is_some_and(|h| h == "viewer"),
            "headless sync requires a private --viewer device"
        );
        *viewer_confirmed = true;
        if response.status() == StatusCode::NO_CONTENT {
            return Ok(());
        }
        let id = response
            .headers()
            .get("x-cairn-id")
            .context("missing operation ID")?
            .to_str()?
            .to_owned();
        let sequence = response
            .headers()
            .get("x-cairn-sequence")
            .context("missing sequence")?
            .to_str()?
            .parse::<usize>()?;
        ensure!(
            sequence == archive.sequence() + 1,
            "non-contiguous encrypted history"
        );
        let mut bytes = Vec::new();
        response
            .take(MAX_ENVELOPE as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|error| transient(format!("download interrupted: {error}")))?;
        archive.ingest(&id, &bytes, || {
            let mut temp = tempfile::NamedTempFile::new_in(cache)?;
            temp.write_all(&bytes)?;
            temp.as_file().sync_all()?;
            temp.persist_noclobber(cache.join(format!("{sequence:012}-{id}")))?;
            File::open(cache)?.sync_all()?;
            Ok(())
        })?;
    }
}

pub fn run(root: &Path, watch: Option<u64>, json: bool) -> Result<()> {
    let pair = Pair::read()?;
    let endpoint = pair.endpoint()?;
    let key = BASE64_STANDARD
        .decode(&pair.key)
        .map_err(|_| anyhow::anyhow!("invalid pairing key"))?;
    let mut archive = Archive::new(pair.share.clone(), &key)?;
    let root = replica::prepare(root, &pair.share)?;
    let cache = root.join(".cairn");
    let writer = File::open(&cache)?;
    writer
        .try_lock()
        .context("another sync owns this replica")?;
    restore(&cache, &mut archive)?;
    let client = Client::builder()
        .redirect(Policy::none())
        .timeout(Duration::from_secs(30))
        .build()?;
    let mut last_pull = fs::read(cache.join(PULLED))
        .ok()
        .and_then(|data| serde_json::from_slice::<Pulled>(&data).ok())
        .map(|pulled| pulled.at);
    let mut failures = 0;
    let mut announced = None;
    loop {
        let mut viewer_confirmed = false;
        let fetched = pull(
            &client,
            &endpoint,
            &pair.token,
            &cache,
            &mut archive,
            &mut viewer_confirmed,
        );
        // Publish only a complete, durable snapshot. A later bad record must
        // still fail the command, even when the preceding snapshot is usable.
        if let Err(error) = fetched {
            if viewer_confirmed && archive.head.is_some() {
                let report = replica::install(&root, &archive).map_err(|install| {
                    anyhow::anyhow!("{error:#}; snapshot install failed: {install:#}")
                })?;
                eprintln!(
                    "Replica {} · {} files · {} encrypted records",
                    report.status, report.files, report.sequence
                );
            }
            if let Some(at) = last_pull {
                eprintln!("Last complete pull {}s ago", now().saturating_sub(at));
            }
            // Network and server outages pass; anything else needs a person.
            let Some(seconds) = watch.filter(|_| error.is::<Transient>()) else {
                return Err(error);
            };
            failures += 1;
            let delay = backoff(seconds, failures);
            eprintln!("cairn: {error:#}; retrying in {delay}s");
            std::thread::sleep(Duration::from_secs(delay));
            continue;
        }
        failures = 0;
        let mut report = replica::install(&root, &archive)?;
        let at = now();
        record(
            &cache,
            &Pulled {
                at,
                snapshot: archive.head,
                rejected: report.rejected,
            },
        )?;
        last_pull = Some(at);
        report.last_pull = last_pull;
        if json {
            println!("{}", serde_json::to_string(&report)?);
        } else {
            println!(
                "{} · {} files · {} encrypted records",
                report.status, report.files, report.sequence
            );
        }
        // A key holder published paths that cannot coexist on disk. Keep serving
        // the last usable snapshot; the next usable one installs automatically.
        if let Some((id, reason)) = &archive.rejected {
            let error = anyhow!("skipped snapshot {id}, its paths conflict: {reason}");
            if watch.is_none() {
                return Err(error);
            }
            if announced != Some(*id) {
                eprintln!("cairn: {error}; waiting for a newer snapshot");
                announced = Some(*id);
            }
        }
        let Some(seconds) = watch else { return Ok(()) };
        std::thread::sleep(Duration::from_secs(seconds));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_private_https_or_loopback() {
        let mut pair = Pair {
            server: "https://example.com/cairn/".into(),
            token: "a".repeat(64),
            key: String::new(),
            share: "d".repeat(32),
        };
        assert_eq!(
            pair.endpoint().unwrap().join("start").unwrap().as_str(),
            format!(
                "https://example.com/cairn/v1/shares/{}/next/start",
                pair.share
            )
        );
        for url in [
            "http://example.com",
            "https://user@host",
            "https://example.com?token=bad",
            "file:///tmp",
        ] {
            pair.server = url.to_owned();
            assert!(pair.endpoint().is_err());
        }
    }

    use archive::fixture::{Writer, archive, share};
    use std::{
        io::{BufRead, BufReader},
        net::TcpListener,
        thread,
    };

    /// Answer one request per connection with each scripted response in turn.
    /// `None` closes the connection without answering.
    fn server(responses: Vec<Option<Vec<u8>>>) -> (Url, thread::JoinHandle<Vec<String>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let pair = Pair {
            server: format!("http://{}/", listener.local_addr().unwrap()),
            token: "a".repeat(64),
            key: String::new(),
            share: share(),
        };
        listener.set_nonblocking(true).unwrap();
        let handle = thread::spawn(move || {
            let timeout = Duration::from_secs(5);
            let deadline = std::time::Instant::now() + timeout;
            let mut requests = Vec::new();
            for response in responses {
                let mut stream = loop {
                    match listener.accept() {
                        Ok((stream, _)) => break stream,
                        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                            assert!(std::time::Instant::now() < deadline, "missing sync request");
                            thread::sleep(Duration::from_millis(2));
                        }
                        Err(error) => panic!("accept failed: {error}"),
                    }
                };
                stream.set_nonblocking(false).unwrap();
                stream.set_read_timeout(Some(timeout)).unwrap();
                stream.set_write_timeout(Some(timeout)).unwrap();
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                assert_ne!(reader.read_line(&mut line).unwrap(), 0, "unexpected EOF");
                requests.push(line.trim().to_owned());
                while line != "\r\n" {
                    line.clear();
                    assert_ne!(reader.read_line(&mut line).unwrap(), 0, "unexpected EOF");
                }
                if let Some(response) = response {
                    stream.write_all(&response).unwrap();
                }
            }
            requests
        });
        (pair.endpoint().unwrap(), handle)
    }

    fn response(status: &str, headers: &[(&str, &str)], body: &[u8]) -> Option<Vec<u8>> {
        let mut head = format!(
            "HTTP/1.1 {status}\r\nconnection: close\r\ncontent-length: {}\r\nx-cairn-role: viewer\r\n",
            body.len()
        );
        for (name, value) in headers {
            head.push_str(&format!("{name}: {value}\r\n"));
        }
        Some([head.as_bytes(), b"\r\n", body].concat())
    }

    fn fetch(responses: Vec<Option<Vec<u8>>>) -> (Result<()>, Archive, Vec<String>) {
        let (endpoint, handle) = server(responses);
        let cache = tempfile::tempdir().unwrap();
        let client = Client::builder()
            .timeout(Duration::from_secs(5))
            .build()
            .unwrap();
        let mut archive = archive();
        let result = pull(
            &client,
            &endpoint,
            &"a".repeat(64),
            cache.path(),
            &mut archive,
            &mut false,
        );
        (result, archive, handle.join().unwrap())
    }

    #[test]
    fn pull_follows_the_cursor_to_the_end_of_history() {
        let mut writer = Writer::default();
        let id = writer.snapshot(&[("a.md", b"one")]);
        let mut responses: Vec<_> = writer
            .records
            .iter()
            .enumerate()
            .map(|(index, (operation, envelope))| {
                let sequence = (index + 1).to_string();
                response(
                    "200 OK",
                    &[("x-cairn-id", operation), ("x-cairn-sequence", &sequence)],
                    envelope,
                )
            })
            .collect();
        responses.push(response("204 No Content", &[], b""));
        let (result, archive, requests) = fetch(responses);
        result.unwrap();
        assert_eq!(archive.head, Some(id));
        let cursors =
            std::iter::once("start").chain(writer.records.iter().map(|(id, _)| id.as_str()));
        let expected: Vec<_> = cursors
            .map(|cursor| format!("GET /v1/shares/{}/next/{cursor} HTTP/1.1", share()))
            .collect();
        assert_eq!(requests, expected);
    }

    #[test]
    fn network_and_server_outages_are_transient() {
        let cut = Some(
            b"HTTP/1.1 200 OK\r\nx-cairn-role: viewer\r\nx-cairn-id: 00000000000000000000000000000001\r\nx-cairn-sequence: 1\r\ncontent-length: 100\r\n\r\nshort"
                .to_vec(),
        );
        for responses in [
            vec![response("503 Service Unavailable", &[], b"")],
            vec![response("502 Bad Gateway", &[], b"")],
            vec![response("429 Too Many Requests", &[], b"")],
            vec![None],
            vec![cut],
        ] {
            let (result, archive, _) = fetch(responses);
            let error = result.unwrap_err();
            assert!(error.is::<Transient>(), "{error:#}");
            assert_eq!(archive.sequence(), 0);
        }
        // Nothing listening: connection refused.
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let pair = Pair {
            server: format!("http://{}/", listener.local_addr().unwrap()),
            token: "a".repeat(64),
            key: String::new(),
            share: share(),
        };
        drop(listener);
        let cache = tempfile::tempdir().unwrap();
        let error = pull(
            &Client::new(),
            &pair.endpoint().unwrap(),
            &pair.token,
            cache.path(),
            &mut archive(),
            &mut false,
        )
        .unwrap_err();
        assert!(error.is::<Transient>(), "{error:#}");
    }

    #[test]
    fn denial_conflicts_and_bad_records_are_permanent() {
        let mut writer = Writer::default();
        writer.snapshot(&[]);
        let (operation, envelope) = &writer.records[0];
        let mut forged = envelope.clone();
        *forged.last_mut().unwrap() ^= 1;
        for responses in [
            vec![response("401 Unauthorized", &[], b"")],
            vec![response("403 Forbidden", &[], b"")],
            vec![response("409 Conflict", &[], b"")],
            vec![response("404 Not Found", &[], b"")],
            vec![response(
                "200 OK",
                &[("x-cairn-id", operation), ("x-cairn-sequence", "1")],
                &forged,
            )],
            vec![response(
                "200 OK",
                &[("x-cairn-id", operation), ("x-cairn-sequence", "2")],
                envelope,
            )],
        ] {
            let (result, _, _) = fetch(responses);
            let error = result.unwrap_err();
            assert!(!error.is::<Transient>(), "{error:#}");
        }
    }

    #[test]
    fn retries_back_off_to_a_cap() {
        assert_eq!(
            (1..=6).map(|n| backoff(60, n)).collect::<Vec<_>>(),
            [60, 120, 240, 480, 900, 900]
        );
        assert_eq!(backoff(3600, 5), 3600);
        assert_eq!(backoff(1, 200), MAX_BACKOFF);
    }

    #[test]
    fn freshness_reports_the_installed_snapshot_and_last_pull() {
        let temp = tempfile::tempdir().unwrap();
        let root = replica::prepare(&temp.path().join("replica"), &share()).unwrap();
        let unknown = freshness(&File::open(&root).unwrap());
        assert_eq!((unknown.snapshot, unknown.last_pull), (None, None));
        let mut writer = Writer::default();
        let mut archive = archive();
        let id = writer.snapshot(&[("a.md", b"one")]);
        writer.feed(&mut archive);
        replica::install(&root, &archive).unwrap();
        let at = now() - 120;
        let pulled = Pulled {
            at,
            snapshot: Some(id),
            rejected: None,
        };
        record(&root.join(".cairn"), &pulled).unwrap();
        let fresh = freshness(&File::open(&root).unwrap());
        assert_eq!(fresh.snapshot, Some(id.to_string()));
        assert_eq!(fresh.last_pull, Some(at));
        assert!((120..130).contains(&fresh.age_seconds.unwrap()));
        assert_eq!(fresh.rejected_snapshot, None);
        // The state file is invisible to history replay.
        let mut restored = archive::fixture::archive();
        restore(&root.join(".cairn"), &mut restored).unwrap();
    }
}
