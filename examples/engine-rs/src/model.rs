//! Where the models come from. They are kept in the Hugging Face Hub cache,
//! in the layout huggingface_hub and hf-hub share, so every checkout and every
//! other tool that asks for the same repository and revision reuses one copy.

use std::ffi::OsString;
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::Command;

use hf_hub::api::sync::{Api, ApiBuilder};
use hf_hub::{Cache, Repo, RepoType};

use crate::segmenter::BoxError;

pub const MODEL_ENV: &str = "VO_ENGINE_RS_MODEL";
pub const WHISPER_MODEL_ENV: &str = "VO_ENGINE_RS_WHISPER_MODEL";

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

#[derive(Debug, PartialEq)]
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

/// whisper.cpp's GGML conversions of OpenAI Whisper (MIT), with a Core ML
/// export of each encoder.
pub const WHISPER: Repository = Repository {
    id: "ggerganov/whisper.cpp",
    revision: "5359861c739e955e79d9a303bcbc70fb988958b1",
};

#[derive(Debug, PartialEq)]
pub struct WhisperModel {
    pub name: &'static str,
    pub file: ModelFile,
    /// The zipped Core ML encoder. whisper.cpp looks for it unpacked next to
    /// the model file, named after the model without its quantization
    /// suffix, so the quantized variants of a size share one encoder.
    pub encoder: ModelFile,
}

impl WhisperModel {
    pub fn encoder_dir_name(&self) -> &'static str {
        self.encoder
            .name
            .strip_suffix(".zip")
            .expect("encoder archives end in .zip")
    }
}

const BASE_ENCODER: ModelFile = ModelFile {
    name: "ggml-base-encoder.mlmodelc.zip",
    sha256: "7e6ab77041942572f239b5b602f8aaa1c3ed29d73e3d8f20abea03a773541089",
};
const SMALL_ENCODER: ModelFile = ModelFile {
    name: "ggml-small-encoder.mlmodelc.zip",
    sha256: "de43fb9fed471e95c19e60ae67575c2bf09e8fb607016da171b06ddad313988b",
};
const LARGE_V3_TURBO_ENCODER: ModelFile = ModelFile {
    name: "ggml-large-v3-turbo-encoder.mlmodelc.zip",
    sha256: "84bedfe895bd7b5de6e8e89a0803dfc5addf8c0c5bc4c937451716bf7cf7988a",
};

pub const WHISPER_MODELS: [WhisperModel; 7] = [
    WhisperModel {
        name: "base",
        file: ModelFile {
            name: "ggml-base.bin",
            sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
        },
        encoder: BASE_ENCODER,
    },
    WhisperModel {
        name: "base-q5_1",
        file: ModelFile {
            name: "ggml-base-q5_1.bin",
            sha256: "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898",
        },
        encoder: BASE_ENCODER,
    },
    WhisperModel {
        name: "small",
        file: ModelFile {
            name: "ggml-small.bin",
            sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
        },
        encoder: SMALL_ENCODER,
    },
    WhisperModel {
        name: "small-q5_1",
        file: ModelFile {
            name: "ggml-small-q5_1.bin",
            sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb",
        },
        encoder: SMALL_ENCODER,
    },
    WhisperModel {
        name: "large-v3-turbo",
        file: ModelFile {
            name: "ggml-large-v3-turbo.bin",
            sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
        },
        encoder: LARGE_V3_TURBO_ENCODER,
    },
    WhisperModel {
        name: "large-v3-turbo-q8_0",
        file: ModelFile {
            name: "ggml-large-v3-turbo-q8_0.bin",
            sha256: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1",
        },
        encoder: LARGE_V3_TURBO_ENCODER,
    },
    WhisperModel {
        name: "large-v3-turbo-q5_0",
        file: ModelFile {
            name: "ggml-large-v3-turbo-q5_0.bin",
            sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        },
        encoder: LARGE_V3_TURBO_ENCODER,
    },
];

/// Where whisper.cpp 1.8.3 looks for the Core ML encoder of a model file
/// (whisper_get_coreml_path_encoder), the path without its extension and
/// without a `-qX_Y` suffix, plus `-encoder.mlmodelc`.
pub fn coreml_encoder_path(model_file: &Path) -> PathBuf {
    let path = model_file.to_string_lossy();
    let mut stem: &str = path.rsplit_once('.').map_or(&path, |(stem, _)| stem);
    if let Some((rest, suffix)) = stem.rsplit_once('-') {
        let b = suffix.as_bytes();
        if b.len() == 4 && b[0] == b'q' && b[2] == b'_' {
            stem = rest;
        }
    }
    PathBuf::from(format!("{stem}-encoder.mlmodelc"))
}

pub const DEFAULT_WHISPER_MODEL: &str = "large-v3-turbo-q5_0";

pub fn whisper_model(name: &str) -> Option<&'static WhisperModel> {
    WHISPER_MODELS.iter().find(|model| model.name == name)
}

/// The recognizer and, for Whisper, which pinned model it runs.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Asr {
    Parakeet,
    Whisper(&'static WhisperModel),
}

impl Asr {
    pub fn model_env(self) -> &'static str {
        match self {
            Asr::Parakeet => MODEL_ENV,
            Asr::Whisper(_) => WHISPER_MODEL_ENV,
        }
    }

    /// Parakeet's model is the snapshot folder, Whisper's is one file in it.
    pub fn cached_model(self, hub: &Path) -> PathBuf {
        match self {
            Asr::Parakeet => PARAKEET.snapshot_dir(hub),
            Asr::Whisper(model) => WHISPER.snapshot_dir(hub).join(model.file.name),
        }
    }

    pub fn fetch_command(self) -> String {
        match self {
            Asr::Parakeet => "engine-rs --fetch-model".into(),
            Asr::Whisper(model) => format!(
                "engine-rs --fetch-model --asr whisper --whisper-model {}",
                model.name
            ),
        }
    }
}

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

/// `--model`, else the model's environment variable, else the pinned model in
/// the cache. None only when nothing places the Hub cache.
pub fn model_path(
    asr: Asr,
    flag: Option<PathBuf>,
    env: Option<OsString>,
    hub: Option<&Path>,
) -> Option<PathBuf> {
    flag.or_else(|| env.filter(|v| !v.is_empty()).map(PathBuf::from))
        .or_else(|| hub.map(|hub| asr.cached_model(hub)))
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

/// Downloads every file of the model the cache lacks or holds with a wrong
/// checksum, and returns the model path a run would use. A complete cache
/// needs no network. Progress goes to stderr.
pub fn fetch(hub: &Path, asr: Asr) -> Result<PathBuf, BoxError> {
    let mut downloader = Downloader::new(hub);
    match asr {
        Asr::Parakeet => {
            for file in &PARAKEET_FILES {
                downloader.file(&PARAKEET, file)?;
            }
        }
        Asr::Whisper(model) => {
            downloader.file(&WHISPER, &model.file)?;
            let snapshot = WHISPER.snapshot_dir(hub);
            let name = model.encoder_dir_name();
            // The archive is checked before it is unpacked, and the folder
            // appears only by a rename once it is complete, so its presence
            // stands for a checked archive.
            if snapshot.join(name).is_dir() {
                note(format_args!("{name} is already unpacked"));
            } else {
                let archive = downloader.file(&WHISPER, &model.encoder)?;
                unpack(&archive, &snapshot, name)?;
                // The unpacked folder is what whisper.cpp reads, and the
                // archive would only double the 1.2 GB of the largest one.
                discard(&archive);
            }
        }
    }
    Ok(asr.cached_model(hub))
}

/// Unpacks the folder `name` of a zip archive into `into`, leaving out the
/// `__MACOSX` resource forks some archives carry.
fn unpack(archive: &Path, into: &Path, name: &str) -> Result<(), BoxError> {
    let partial = into.join(format!(".{name}.partial"));
    let _ = std::fs::remove_dir_all(&partial);
    note(format_args!("unpacking {name}"));
    let status = Command::new("unzip")
        .arg("-q")
        .arg(archive)
        .args(["-x", "__MACOSX/*", "-d"])
        .arg(&partial)
        .status()
        .map_err(|e| format!("cannot run unzip: {e}"));
    let unpacked = partial.join(name);
    let result = match status {
        Err(message) => Err(message),
        Ok(status) if !status.success() => {
            Err(format!("unzip {} failed with {status}", archive.display()))
        }
        Ok(_) if !unpacked.is_dir() => Err(format!("{} holds no {name}", archive.display())),
        Ok(_) => std::fs::rename(&unpacked, into.join(name))
            .map_err(|e| format!("cannot move {name} into {}: {e}", into.display())),
    };
    let _ = std::fs::remove_dir_all(&partial);
    result.map_err(Into::into)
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
    fn model_path_prefers_flag_then_env_then_cache() {
        let whisper = Asr::Whisper(whisper_model(DEFAULT_WHISPER_MODEL).unwrap());
        for asr in [Asr::Parakeet, whisper] {
            let env = os("/env");
            let hub = Path::new("/hub");
            assert_eq!(
                model_path(asr, Some("/flag".into()), env.clone(), Some(hub)),
                Some(PathBuf::from("/flag"))
            );
            assert_eq!(
                model_path(asr, None, env, Some(hub)),
                Some(PathBuf::from("/env"))
            );
            assert_eq!(
                model_path(asr, None, os(""), Some(hub)),
                Some(asr.cached_model(hub))
            );
            assert_eq!(model_path(asr, None, None, None), None);
        }
    }

    #[test]
    fn whisper_model_is_a_file_in_the_pinned_snapshot() {
        let model = whisper_model("small-q5_1").unwrap();
        assert_eq!(
            Asr::Whisper(model).cached_model(Path::new("/hub")),
            PathBuf::from(
                "/hub/models--ggerganov--whisper.cpp/snapshots/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-small-q5_1.bin"
            )
        );
        assert_eq!(Asr::Whisper(model).model_env(), WHISPER_MODEL_ENV);
        assert_eq!(Asr::Parakeet.model_env(), MODEL_ENV);
        assert!(whisper_model("large").is_none());
        assert!(whisper_model(DEFAULT_WHISPER_MODEL).is_some());
    }

    #[test]
    fn each_encoder_folder_is_where_whisper_cpp_looks() {
        let snapshot = Path::new("/s");
        for model in &WHISPER_MODELS {
            assert_eq!(
                coreml_encoder_path(&snapshot.join(model.file.name)),
                snapshot.join(model.encoder_dir_name()),
                "{}",
                model.name
            );
        }
        assert_eq!(
            coreml_encoder_path(Path::new("/m/my-model-q4_1.bin")),
            PathBuf::from("/m/my-model-encoder.mlmodelc")
        );
        assert_eq!(
            coreml_encoder_path(Path::new("/m/model")),
            PathBuf::from("/m/model-encoder.mlmodelc")
        );
    }

    #[test]
    fn unpack_moves_the_folder_in_whole_and_skips_resource_forks() {
        let dir = std::env::temp_dir().join(format!("engine-rs-unpack-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let source = dir.join("source");
        std::fs::create_dir_all(source.join("m.mlmodelc/weights")).unwrap();
        std::fs::create_dir_all(source.join("__MACOSX/m.mlmodelc")).unwrap();
        std::fs::write(source.join("m.mlmodelc/weights/weight.bin"), b"w").unwrap();
        std::fs::write(source.join("__MACOSX/m.mlmodelc/._weights"), b"r").unwrap();
        let archive = dir.join("m.mlmodelc.zip");
        let zipped = Command::new("zip")
            .current_dir(&source)
            .args(["-q", "-r"])
            .arg(&archive)
            .args(["m.mlmodelc", "__MACOSX"])
            .status()
            .unwrap();
        assert!(zipped.success());
        let into = dir.join("snapshot");
        std::fs::create_dir_all(&into).unwrap();

        unpack(&archive, &into, "m.mlmodelc").unwrap();
        assert_eq!(
            std::fs::read(into.join("m.mlmodelc/weights/weight.bin")).unwrap(),
            b"w"
        );
        let mut left: Vec<_> = std::fs::read_dir(&into)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        left.sort();
        assert_eq!(left, ["m.mlmodelc"]);

        assert!(unpack(&archive, &into, "other.mlmodelc").is_err());
        assert!(!into.join(".other.mlmodelc.partial").exists());
        std::fs::remove_dir_all(&dir).unwrap();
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
