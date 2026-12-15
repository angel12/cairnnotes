//! Pull-only private replicas. Pairing material is supplied through stdin and never persisted.
mod archive;
mod replica;

use anyhow::{Context, Result, bail, ensure};
use archive::Archive;
use base64::prelude::*;
use reqwest::{StatusCode, Url, blocking::Client, redirect::Policy};
use serde::Deserialize;
use std::{
    fs::{self, File},
    io::{self, IsTerminal, Read, Write},
    path::Path,
    time::Duration,
};

const MAX_ENVELOPE: usize = 1024 * 1024;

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
        let response = client
            .get(url)
            .bearer_auth(token)
            .send()
            .context("cannot reach sync server")?;
        match response.status() {
            StatusCode::OK | StatusCode::NO_CONTENT => (),
            StatusCode::CONFLICT => bail!(
                "server lost the saved cursor, preserve the replica and verify server history"
            ),
            StatusCode::FORBIDDEN | StatusCode::UNAUTHORIZED => bail!("device denied or revoked"),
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
            .read_to_end(&mut bytes)?;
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
                    anyhow::anyhow!("{error}; snapshot install failed: {install}")
                })?;
                eprintln!(
                    "Replica {} · {} files · {} encrypted records",
                    report.status, report.files, report.sequence
                );
            }
            return Err(error);
        }
        let report = replica::install(&root, &archive)?;
        if json {
            println!("{}", serde_json::to_string(&report)?);
        } else {
            println!(
                "{} · {} files · {} encrypted records",
                report.status, report.files, report.sequence
            );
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
}
