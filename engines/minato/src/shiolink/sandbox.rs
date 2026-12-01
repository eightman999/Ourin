use std::ffi::{CStr, CString};
use std::io;
use std::os::raw::{c_char, c_int, c_ulonglong};
use std::path::{Path, PathBuf};

extern "C" {
    fn sandbox_init(
        profile: *const c_char,
        flags: c_ulonglong,
        errorbuf: *mut *mut c_char,
    ) -> c_int;
    fn sandbox_free_error(errorbuf: *mut c_char);
}

pub fn close_inherited_descriptors() -> io::Result<()> {
    let mut descriptors = Vec::new();
    for item in std::fs::read_dir("/dev/fd")? {
        if let Ok(descriptor) = item?.file_name().to_string_lossy().parse::<c_int>() {
            if descriptor > libc::STDERR_FILENO {
                descriptors.push(descriptor);
            }
        }
    }
    for descriptor in descriptors {
        // The enumeration directory's descriptor may have been closed already.
        unsafe { libc::close(descriptor) };
    }
    Ok(())
}

fn quoted_path(path: &Path) -> io::Result<String> {
    let path = path
        .to_str()
        .filter(|s| !s.chars().any(char::is_control))
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid sandbox path"))?;
    let escaped = path.replace('\\', "\\\\").replace('"', "\\\"");
    Ok(format!("\"{escaped}\""))
}

pub struct GhostScope {
    directory: PathBuf,
    root: PathBuf,
}

fn ghost_master(directory: &Path) -> Option<&Path> {
    directory.ancestors().find(|path| {
        path.file_name()
            .is_some_and(|name| name.eq_ignore_ascii_case("master"))
            && path
                .parent()
                .and_then(Path::file_name)
                .is_some_and(|name| name.eq_ignore_ascii_case("ghost"))
    })
}

impl GhostScope {
    pub fn new(path: &Path) -> io::Result<Self> {
        let invalid = || {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "expected a directory under ghost/master",
            )
        };
        if !path.is_absolute() {
            return Err(invalid());
        }
        let requested_master = ghost_master(path).ok_or_else(invalid)?;
        let requested_root = requested_master
            .ancestors()
            .nth(2)
            .ok_or_else(invalid)?
            .canonicalize()?;
        let directory = path.canonicalize()?;
        if !directory.starts_with(requested_master.canonicalize()?) || !directory.is_dir() {
            return Err(invalid());
        }
        let root = ghost_master(&directory)
            .and_then(|master| master.ancestors().nth(2))
            .filter(|path| path.parent().is_some() && path.starts_with(&requested_root))
            .ok_or_else(invalid)?
            .to_owned();
        Ok(Self { directory, root })
    }

    pub fn directory(&self) -> &Path {
        &self.directory
    }

    pub fn enter(&self) -> io::Result<()> {
        let root = quoted_path(&self.root)?;
        let directory = quoted_path(&self.directory)?;
        let mut policy = format!(
            "(version 1) (deny default) (allow sysctl-read)\n\
             (allow file-read* file-map-executable (subpath \"/usr/lib\") (subpath \"/System/Library\"))\n\
             (allow file-read* (literal \"/private/etc/localtime\") (subpath \"/usr/share/zoneinfo\")\n\
                 (subpath \"/private/var/db/timezone/zoneinfo\"))\n\
             (allow file-read* (subpath {root}))\n\
             (allow file-write* (subpath {directory}))\n\
             (deny file-map-executable (subpath {root}))"
        );
        // Canonical path walks may stat ancestors. Only metadata is permitted there.
        for path in self.root.ancestors().skip(1) {
            policy.push_str(&format!(
                "(allow file-read-metadata (literal {}))",
                quoted_path(path)?
            ));
        }
        let profile = CString::new(policy)?;
        let mut error = std::ptr::null_mut();
        let status = unsafe { sandbox_init(profile.as_ptr(), 0, &mut error) };
        let message = if error.is_null() {
            "macOS Minato sandbox failed".to_owned()
        } else {
            let text = unsafe { CStr::from_ptr(error) }
                .to_string_lossy()
                .into_owned();
            unsafe { sandbox_free_error(error) };
            text
        };
        if status != 0 {
            return Err(io::Error::other(message));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests;
