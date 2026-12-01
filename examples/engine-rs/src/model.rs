//! Where the model comes from. It is kept in the Hugging Face Hub cache, in
//! the layout huggingface_hub and hf-hub share, so every checkout and every
//! other tool that asks for the same repository and revision reuses one copy.

use std::ffi::OsString;
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use hf_hub::api::sync::{Api, ApiBuilder};
use hf_hub::{Cache, Repo, RepoType};

use crate::segmenter::BoxError;

pub const MODEL_ENV: &str = "VO_ENGINE_RS_MODEL";

/// A Hugging Face model repository at a fixed revision. The revision plus
/// the SHA-256 checks mean an upstream re-export cannot change a model under
/// a working build.
pub struct Repository {
    pub id: &'static str,
    pub revision: &'static str,
}

impl Repository {
    fn repo(&self) -> Repo {
        Repo::with_revision(
            self.id.to_string(),
            RepoType::Model,
            self.revision.to_string(),
        )
    }

    /// The snapshot folder of the pinned revision. Its name is the commit
    /// hash itself, so finding it needs neither the `refs` folder nor the
    /// network.
    pub fn snapshot_dir(&self, hub: &Path) -> PathBuf {
        Cache::new(hub.to_path_buf())
            .repo(self.repo())
            .pointer_path(self.revision)
    }
}

/// The int8 ONNX export of NVIDIA Parakeet TDT 0.6b v3 (CC-BY-4.0).
pub const PARAKEET: Repository = Repository {
    id: "istupakov/parakeet-tdt-0.6b-v3-onnx",
    revision: "8f23f0c03c8761650bdb5b40aaf3e40d2c15f1ce",
};

pub struct ModelFile {
    pub name: &'static str,
    pub sha256: &'static str,
}

/// The files `ParakeetModel::load` reads with `Quantization::Int8`.
pub const PARAKEET_FILES: [ModelFile; 4] = [
    ModelFile {
        name: "encoder-model.int8.onnx",
        sha256: "6139d2fa7e1b086097b277c7149725edbab89cc7c7ae64b23c741be4055aff09",
    },
    ModelFile {
        name: "decoder_joint-model.int8.onnx",
        sha256: "eea7483ee3d1a30375daedc8ed83e3960c91b098812127a0d99d1c8977667a70",
    },
    ModelFile {
        name: "nemo128.onnx",
        sha256: "a9fde1486ebfcc08f328d75ad4610c67835fea58c73ba57e3209a6f6cf019e9f",
    },
    ModelFile {
        name: "vocab.txt",
        sha256: "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d",
    },
];

/// The variables that place the Hub cache, read once so tests can pass
/// their own.
#[derive(Default)]
pub struct HubEnv {
    pub hf_hub_cache: Option<OsString>,
    pub hf_home: Option<OsString>,
    pub xdg_cache_home: Option<OsString>,
    pub home: Option<OsString>,
}

impl HubEnv {
    pub fn from_process() -> Self {
        HubEnv {
            hf_hub_cache: std::env::var_os("HF_HUB_CACHE"),
            hf_home: std::env::var_os("HF_HOME"),
            xdg_cache_home: std::env::var_os("XDG_CACHE_HOME"),
            home: std::env::var_os("HOME"),
        }
    }
}

/// `$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `$XDG_CACHE_HOME/huggingface/hub`,
/// else `~/.cache/huggingface/hub`, the order huggingface_hub uses. An empty
/// variable counts as unset.
pub fn hub_cache_dir(env: &HubEnv) -> Option<PathBuf> {
    let set = |value: &Option<OsString>| value.clone().filter(|v| !v.is_empty()).map(PathBuf::from);
    if let Some(dir) = set(&env.hf_hub_cache) {
        return Some(dir);
    }
    let hf_home = set(&env.hf_home).or_else(|| {
        set(&env.xdg_cache_home)
            .or_else(|| set(&env.home).map(|home| home.join(".cache")))
            .map(|cache| cache.join("huggingface"))
    })?;
    Some(hf_home.join("hub"))
}

/// `--model`, else `$VO_ENGINE_RS_MODEL`, else the cached snapshot. None only
/// when nothing places the Hub cache.
pub fn model_dir(
    flag: Option<PathBuf>,
    env: Option<OsString>,
    hub: Option<&Path>,
) -> Option<PathBuf> {
    flag.or_else(|| env.filter(|v| !v.is_empty()).map(PathBuf::from))
        .or_else(|| hub.map(|hub| PARAKEET.snapshot_dir(hub)))
}

pub fn sha256_hex(path: &Path) -> io::Result<String> {
    let mut file = File::open(path)?;
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    let mut buffer = vec![0u8; 1 << 20];
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => context.update(&buffer[..read]),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    Ok(context
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

pub fn verify(path: &Path, sha256: &str) -> Result<(), String> {
    let actual = sha256_hex(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    if actual == sha256 {
        Ok(())
    } else {
        Err(format!(
            "checksum mismatch for {}, expected SHA-256 {sha256}, got {actual}",
            path.display()
        ))
    }
}

/// Removes a snapshot entry and the blob it links to, so the next fetch
/// downloads the file again instead of finding the bad copy.
fn discard(path: &Path) {
    if let Ok(blob) = std::fs::canonicalize(path) {
        let _ = std::fs::remove_file(blob);
    }
    let _ = std::fs::remove_file(path);
}

/// Downloads every Parakeet file the snapshot lacks or holds with a wrong
/// checksum. A complete snapshot needs no network. Progress goes to stderr.
pub fn fetch(hub: &Path) -> Result<PathBuf, BoxError> {
    let mut downloader = Downloader::new(hub);
    for file in &PARAKEET_FILES {
        downloader.file(&PARAKEET, file)?;
    }
    Ok(PARAKEET.snapshot_dir(hub))
}

/// Builds the Hub client only when a file is missing, so a complete cache
/// never touches the network.
struct Downloader<'a> {
    hub: &'a Path,
    api: Option<Api>,
}

impl<'a> Downloader<'a> {
    fn new(hub: &'a Path) -> Self {
        Downloader { hub, api: None }
    }

    /// Returns the snapshot path of `file` once it holds the pinned bytes,
    /// downloading it when it is missing or its checksum does not match.
    fn file(&mut self, repository: &Repository, file: &ModelFile) -> Result<PathBuf, BoxError> {
        let path = repository.snapshot_dir(self.hub).join(file.name);
        if path.is_file() {
            match verify(&path, file.sha256) {
                Ok(()) => {
                    note(format_args!("{} is already cached", file.name));
                    return Ok(path);
                }
                Err(message) => {
                    note(format_args!("{message}, downloading it again"));
                    discard(&path);
                }
            }
        }
        let api = match &mut self.api {
            Some(api) => api,
            None => {
                let mut builder = ApiBuilder::from_cache(Cache::new(self.hub.to_path_buf()));
                if let Some(endpoint) = std::env::var("HF_ENDPOINT").ok().filter(|v| !v.is_empty())
                {
                    builder = builder.with_endpoint(endpoint);
                }
                self.api.insert(builder.build()?)
            }
        };
        note(format_args!(
            "downloading {} from {} at {}",
            file.name, repository.id, repository.revision
        ));
        api.repo(repository.repo()).download(file.name)?;
        if let Err(message) = verify(&path, file.sha256) {
            discard(&path);
            return Err(message.into());
        }
        Ok(path)
    }
}

fn note(message: std::fmt::Arguments) {
    let _ = writeln!(io::stderr(), "engine-rs: {message}");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn os(value: &str) -> Option<OsString> {
        Some(OsString::from(value))
    }

    #[test]
    fn hub_cache_follows_the_huggingface_hub_order() {
        let mut env = HubEnv {
            hf_hub_cache: os("/hub-cache"),
            hf_home: os("/hf-home"),
            xdg_cache_home: os("/xdg"),
            home: os("/home"),
        };
        assert_eq!(hub_cache_dir(&env), Some(PathBuf::from("/hub-cache")));
        env.hf_hub_cache = None;
        assert_eq!(hub_cache_dir(&env), Some(PathBuf::from("/hf-home/hub")));
        env.hf_home = None;
        assert_eq!(
            hub_cache_dir(&env),
            Some(PathBuf::from("/xdg/huggingface/hub"))
        );
        env.xdg_cache_home = None;
        assert_eq!(
            hub_cache_dir(&env),
            Some(PathBuf::from("/home/.cache/huggingface/hub"))
        );
        env.home = None;
        assert_eq!(hub_cache_dir(&env), None);
    }

    #[test]
    fn empty_variables_count_as_unset() {
        let env = HubEnv {
            hf_hub_cache: os(""),
            hf_home: os(""),
            xdg_cache_home: os(""),
            home: os("/home"),
        };
        assert_eq!(
            hub_cache_dir(&env),
            Some(PathBuf::from("/home/.cache/huggingface/hub"))
        );
    }

    #[test]
    fn snapshot_is_the_pinned_commit_folder() {
        assert_eq!(
            PARAKEET.snapshot_dir(Path::new("/hub")),
            PathBuf::from(
                "/hub/models--istupakov--parakeet-tdt-0.6b-v3-onnx/snapshots/8f23f0c03c8761650bdb5b40aaf3e40d2c15f1ce"
            )
        );
    }

    #[test]
    fn model_dir_prefers_flag_then_env_then_cache() {
        let env = os("/env");
        let hub = Path::new("/hub");
        assert_eq!(
            model_dir(Some("/flag".into()), env.clone(), Some(hub)),
            Some(PathBuf::from("/flag"))
        );
        assert_eq!(model_dir(None, env, Some(hub)), Some(PathBuf::from("/env")));
        assert_eq!(
            model_dir(None, os(""), Some(hub)),
            Some(PARAKEET.snapshot_dir(hub))
        );
        assert_eq!(model_dir(None, None, None), None);
    }

    #[test]
    fn verify_checks_the_sha256() {
        let dir = std::env::temp_dir().join(format!("engine-rs-verify-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("abc");
        std::fs::write(&path, b"abc").unwrap();
        let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        assert_eq!(sha256_hex(&path).unwrap(), abc);
        assert!(verify(&path, abc).is_ok());
        assert!(verify(&path, &"0".repeat(64)).is_err());
        assert!(verify(&dir.join("missing"), abc).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
