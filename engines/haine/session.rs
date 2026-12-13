// One SHIOLINK process owns one instance of the upstream static state.
pub struct Session {
    original: Option<Vec<u8>>,
}

fn replace_file(path: &str, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let parent = std::path::Path::new(path)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(std::path::Path::new("."));
    let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist(path)?;
    Ok(())
}

fn check_file(path: &str) -> std::io::Result<bool> {
    use std::os::unix::fs::MetadataExt;
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.is_file() && meta.nlink() == 1 => Ok(true),
        Ok(_) => Err(std::io::Error::other(format!(
            "unexpected file type: {path}"
        ))),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err),
    }
}

fn read_save() -> std::io::Result<Option<Vec<u8>>> {
    if !check_file("vars.json")? {
        return Ok(None);
    }
    use std::io::Read;
    let mut bytes = Vec::new();
    const MAX: u64 = 16 * 1024 * 1024;
    File::open("vars.json")?
        .take(MAX + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX {
        return Err(std::io::Error::other("oversized Haine save"));
    }
    Ok(Some(bytes))
}

impl Session {
    pub fn load(directory: &std::path::Path) -> Result<Self, String> {
        // This is a compiled ghost. The name alone cannot establish compatibility.
        // Check the original DLL before the upstream logger or save code can run.
        use std::io::Read;
        extern "C" {
            fn CC_SHA256(data: *const u8, len: u32, digest: *mut u8) -> *mut u8;
        }
        std::env::set_current_dir(directory).map_err(|e| e.to_string())?;
        let dll = std::path::Path::new("haine.dll");
        let meta = dll.symlink_metadata().map_err(|e| e.to_string())?;
        let mut bytes = Vec::new();
        if !meta.is_file() || meta.len() != DLL_SIZE {
            return Err("unexpected haine.dll".into());
        }
        File::open(dll)
            .map_err(|e| e.to_string())?
            .take(DLL_SIZE + 1)
            .read_to_end(&mut bytes)
            .map_err(|e| e.to_string())?;
        let mut digest = [0u8; 32];
        unsafe { CC_SHA256(bytes.as_ptr(), bytes.len() as u32, digest.as_mut_ptr()) };
        if digest != DLL_SHA256 {
            return Err("incompatible haine.dll revision".into());
        }
        for name in ["haine.log", "debug", "vars.json.bak"] {
            check_file(name).map_err(|e| e.to_string())?;
        }
        let original = read_save().map_err(|e| e.to_string())?;
        if original.is_none() && std::path::Path::new("vars.json.bak").exists() {
            return Err("vars.json missing, backup preserved".into());
        }
        common_load_procedure(directory.to_str().ok_or("invalid directory")?)
            .map_err(|_| "Haine initialization failed")?;
        if !matches!(
            *get_read(&LOAD_STATUS),
            LoadStatus::FirstBoot | LoadStatus::Success | LoadStatus::SuccessNoBackup
        ) {
            return Err("incomplete Haine save, original and backup preserved".into());
        }
        Ok(Self { original })
    }

    pub fn request(&mut self, bytes: &[u8]) -> Vec<u8> {
        // Mirror Haine's DLL request boundary. Some handlers index optional
        // references directly and can panic on an incomplete event.
        panic::catch_unwind(|| Self::handle_request(bytes))
            .unwrap_or_else(|_| new_response_nocontent().to_string().into_bytes())
    }

    fn handle_request(bytes: &[u8]) -> Vec<u8> {
        let Some(req) = std::str::from_utf8(bytes)
            .ok()
            .and_then(|s| Request::parse(s).ok())
        else {
            return b"SHIORI/3.0 400 Bad Request\r\n\r\n".to_vec();
        };
        let mut response = events::handle_request(&req).unwrap_or_else(|err| {
            let mut response = new_response_nocontent();
            add_error_description(&mut response, &err.to_string());
            response
        });
        // A SHIORI header occupies one wire line. Haine's opening contains
        // a literal LF and indentation after a page break. Join continuations
        // before serializing, preserving Sakura Script's explicit \n and \x.
        for (_, value) in response.headers.iter_mut() {
            if value.contains(['\r', '\n']) {
                let mut lines = value.split(['\r', '\n']);
                let mut joined = lines.next().unwrap_or_default().to_owned();
                for line in lines {
                    joined.push_str(line.trim_start_matches([' ', '\t']));
                }
                *value = joined;
            }
        }
        response.to_string().into_bytes()
    }

    pub fn unload(self) -> Result<(), Box<dyn std::error::Error>> {
        if read_save()? != self.original {
            return Err("vars.json changed during session".into());
        }
        check_file("vars.json.bak")?;
        if get_read(&LOAD_STATUS).should_save() {
            save_global_variables()?;
        }
        reset_volatile_variables();
        Ok(())
    }
}
