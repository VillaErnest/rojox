use std::{fs, path::Path};

use serde::{Deserialize, Serialize};

pub const CONFIG_FILE_NAME: &str = "rojox.toml";

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RojoxConfig {
    #[serde(default)]
    pub mirror: Option<MirrorConfig>,
    #[serde(default)]
    pub owned: Option<OwnedConfig>,
    #[serde(default)]
    pub serve: ServeDefaults,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServeDefaults {
    #[serde(default)]
    pub sourcemap: Option<String>,
    #[serde(default)]
    pub sourcemap_non_scripts: bool,
    #[serde(default)]
    pub place_ids: Vec<u64>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MirrorConfig {
    #[serde(default)]
    pub roots: Vec<String>,
    #[serde(default = "default_mirror_dir")]
    pub dir: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OwnedConfig {
    #[serde(default)]
    pub paths: Vec<String>,
}

fn default_mirror_dir() -> String {
    "studio".to_owned()
}

impl RojoxConfig {
    pub fn load(project_dir: &Path) -> Self {
        let path = project_dir.join(CONFIG_FILE_NAME);
        let contents = match fs::read_to_string(&path) {
            Ok(contents) => contents,
            Err(_) => return Self::default(),
        };
        match toml::from_str(&contents) {
            Ok(config) => {
                log::info!("Loaded {}", path.display());
                config
            }
            Err(err) => {
                log::warn!("Ignoring {}: {}", path.display(), err);
                Self::default()
            }
        }
    }

    pub fn owned_paths(&self) -> Vec<String> {
        self.owned
            .as_ref()
            .map(|owned| owned.paths.clone())
            .unwrap_or_default()
    }

    pub fn mirror_roots(&self) -> Vec<String> {
        self.mirror
            .as_ref()
            .map(|mirror| mirror.roots.clone())
            .unwrap_or_default()
    }
}
