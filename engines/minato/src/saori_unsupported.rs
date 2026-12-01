//! Minato's Windows SAORI ABI is unavailable in the macOS helper.

use std::{collections::HashMap, path::Path, sync::Arc, time::Duration};

pub enum SaoriDll {}

impl SaoriDll {
    pub fn load(path: &Path) -> Result<Self, String> {
        Err(format!(
            "macOS版MinatoはWindows SAORI DLLを実行できません: {}",
            path.display()
        ))
    }
}

pub fn request_with_timeout(
    _dll: Arc<SaoriDll>,
    _args: Vec<String>,
    _timeout: Duration,
) -> Option<HashMap<String, String>> {
    None
}
