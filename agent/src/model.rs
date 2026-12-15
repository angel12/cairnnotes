//! Only the explicit installer accesses the network. Inference accepts pinned local assets.
use model2vec_rs::model::StaticModel;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Read},
    path::{Path, PathBuf},
    time::Duration,
};

const REPO: &str = "https://huggingface.co/minishlab/potion-base-8M/resolve/bf8b056651a2c21b8d2565580b8569da283cab23";

struct Asset {
    name: &'static str,
    bytes: u64,
    sha256: &'static str,
}
const ASSETS: [Asset; 3] = [
    Asset {
        name: "tokenizer.json",
        bytes: 683666,
        sha256: "e67e803f624fb4d67dea1c730d06e1067e1b14d830e2c2202569e3ef0f70bb50",
    },
    Asset {
        name: "model.safetensors",
        bytes: 30236760,
        sha256: "f65d0f325faadc1e121c319e2faa41170d3fa07d8c89abd48ca5358d9a223de2",
    },
    Asset {
        name: "config.json",
        bytes: 202,
        sha256: "2a6ac0e9aaa356a68a5688070db78fc3a464fefe85d2f06a1905ce3718687553",
    },
];

impl Asset {
    fn verified(&self, input: impl Read) -> io::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        input.take(self.bytes + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 != self.bytes
            || format!("{:x}", Sha256::digest(&bytes)) != self.sha256
        {
            return Err(io::Error::other(format!(
                "model checksum failed for {}",
                self.name
            )));
        }
        Ok(bytes)
    }
}

pub fn default_directory() -> Option<PathBuf> {
    std::env::home_dir().map(|p| p.join(".cache/cairn/potion-base-8M-bf8b0566"))
}

pub fn load(dir: &Path) -> io::Result<StaticModel> {
    let read = |asset: &Asset| asset.verified(fs::File::open(dir.join(asset.name))?);
    StaticModel::from_bytes(
        read(&ASSETS[0])?,
        read(&ASSETS[1])?,
        read(&ASSETS[2])?,
        Some(true),
    )
    .map_err(io::Error::other)
}

pub fn install(dir: &Path) -> anyhow::Result<()> {
    if dir.try_exists()? {
        load(dir)?;
        return Ok(());
    }
    let parent = dir
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    fs::create_dir_all(parent)?;
    let staging = tempfile::tempdir_in(parent)?;
    let client = reqwest::blocking::Client::builder()
        .https_only(true)
        .timeout(Duration::from_secs(180))
        .build()?;
    for asset in &ASSETS {
        let response = client
            .get(format!("{REPO}/{}", asset.name))
            .send()?
            .error_for_status()?;
        fs::write(staging.path().join(asset.name), asset.verified(response)?)?;
    }
    load(staging.path())?;
    rustix::fs::renameat_with(
        rustix::fs::CWD,
        staging.path(),
        rustix::fs::CWD,
        dir,
        rustix::fs::RenameFlags::NOREPLACE,
    )?;
    Ok(())
}
