//! Names visible to the emulator are generated from individual approved
//! snapshots. Never enumerate a real directory or open a platform path.
use crate::saves::Store;
use crate::vm::{encode, DLL_DIR};
use anyhow::{ensure, Result};
use std::collections::BTreeMap;
use unicode_normalization::UnicodeNormalization;

pub const MAX_DICTIONARY: usize = 8 * 1024 * 1024;
const MAX_TOTAL: usize = 32 * 1024 * 1024;
const MAX_FILES: usize = 128;
pub const STATE: &str = "values.dat";
pub const SHELL: &str = "ourinshell/descript.txt";
const SHELL_DIR: &str = "ourinshell";
pub const MAX_SHELL: usize = 4096;

/// Request-scoped scratch space. Never part of the dictionary or save maps.
pub struct Shell {
    pub bytes: Vec<u8>,
    pub failed: bool,
}

impl Shell {
    pub fn resize(&mut self, len: usize) -> Result<&mut Vec<u8>, u32> {
        if len > MAX_SHELL {
            self.failed = true;
            return Err(112);
        }
        self.bytes.resize(len, 0);
        Ok(&mut self.bytes)
    }
}

#[derive(Default)]
pub struct Catalog {
    items: BTreeMap<String, Vec<u8>>,
    names: BTreeMap<String, String>,
    total: usize,
    pub shell: Option<Shell>,
}

#[derive(Clone, Debug)]
pub struct Info {
    pub name: String,
    pub size: usize,
    pub attr: u32,
}

impl Info {
    pub fn attributes(&self) -> Vec<u8> {
        let mut data = vec![0; 36]; // WIN32_FILE_ATTRIBUTE_DATA
        data[0..4].copy_from_slice(&self.attr.to_le_bytes());
        // Synthetic, stable timestamp, never a host file timestamp.
        for pos in [4, 12, 20] {
            data[pos..pos + 8].copy_from_slice(&116_444_736_000_000_000u64.to_le_bytes());
        }
        data[32..36].copy_from_slice(&(self.size as u32).to_le_bytes());
        data
    }

    pub fn find_data(&self, wide: bool) -> Option<Vec<u8>> {
        let name = encode(&self.name, wide);
        if name.len() >= if wide { 520 } else { 260 } {
            return None;
        }
        let mut out = self.attributes();
        out.resize(if wide { 592 } else { 320 }, 0);
        out[44..44 + name.len()].copy_from_slice(&name);
        Some(out)
    }
}

fn fold(s: &str) -> String {
    s.nfc().collect::<String>().to_lowercase()
}

fn legal(part: &str) -> bool {
    !part.is_empty()
        && !part.starts_with('.')
        && !part.ends_with([' ', '.'])
        && !part.contains(['\\', ':', '*', '?', '<', '>', '"', '|'])
        && !part.chars().any(char::is_control)
}

/// Normalize only paths below the fixed guest module. Never collapse '..'.
pub fn key(input: &str, pattern: bool) -> Option<String> {
    if input.len() > 1024 {
        return None;
    }
    let normalized = fold(&input.replace('/', "\\"));
    let prefix = DLL_DIR.to_ascii_lowercase();
    let rest = normalized.strip_prefix(&prefix).unwrap_or(&normalized);
    if rest == prefix.trim_end_matches('\\') || rest == "." {
        return Some(String::new());
    }
    if rest.starts_with('\\') || rest.contains(':') {
        return None;
    }
    let mut parts = Vec::new();
    let mut it = rest.split('\\').peekable();
    while let Some(part) = it.next() {
        if part.is_empty() || part == "." {
            continue;
        }
        let wildcard = pattern && it.peek().is_none() && legal(&part.replace(['*', '?'], "x"));
        if !(legal(part) || wildcard) {
            return None;
        }
        parts.push(part);
    }
    Some(parts.join("/"))
}

/// A lexical guest path. Keep the caller's spelling for GetFullPathName
/// while applying exactly the same containment rules as the virtual files.
pub fn full_path(input: &str) -> Option<String> {
    if input.is_empty() {
        return None;
    }
    let id = key(input, false)?;
    if id.is_empty() {
        return Some(DLL_DIR.trim_end_matches('\\').into());
    }
    let normalized = input.replace('/', "\\");
    let relative = if normalized
        .get(..DLL_DIR.len())
        .is_some_and(|s| s.eq_ignore_ascii_case(DLL_DIR))
    {
        &normalized[DLL_DIR.len()..]
    } else {
        &normalized
    };
    let components = relative
        .split('\\')
        .filter(|p| !p.is_empty() && *p != ".")
        .collect::<Vec<_>>();
    let mut path = format!("{DLL_DIR}{}", components.join("\\"));
    if normalized.ends_with('\\') {
        path.push('\\');
    }
    (key(&path, false).as_deref() == Some(&id)).then_some(path)
}

fn wildcard(pattern: &str, name: &str) -> bool {
    if matches!(pattern, "*" | "*.*") {
        return true;
    }
    let p: Vec<_> = pattern.chars().collect();
    let n: Vec<_> = name.chars().collect();
    let (mut a, mut b, mut back) = (0, 0, None);
    while b < n.len() {
        if a < p.len() && (p[a] == '?' || p[a] == n[b]) {
            a += 1;
            b += 1;
        } else if p.get(a) == Some(&'*') {
            a += 1;
            back = Some((a, b));
        } else if let Some((star, start)) = back {
            b = start + 1;
            a = star;
            back = Some((star, b));
        } else {
            return false;
        }
    }
    p[a..].iter().all(|c| *c == '*')
}

impl Catalog {
    pub fn attach(&mut self, path: &str, bytes: Vec<u8>, store: &Store) -> Result<()> {
        ensure!(
            self.items.len() < MAX_FILES
                && bytes.len() <= MAX_DICTIONARY
                && self.total + bytes.len() <= MAX_TOTAL,
            "dictionary limit"
        );
        ensure!(
            path.len() <= 512
                && path.split('/').all(legal)
                && matches!(
                    path.rsplit('.')
                        .next()
                        .unwrap()
                        .to_ascii_lowercase()
                        .as_str(),
                    "txt" | "dic" | "aym" | "uka" | "ini" | "cfg" | "kis"
                )
                && path.rsplit('/').next().unwrap().contains('.'),
            "invalid dictionary path"
        );
        let len = bytes.len();
        self.insert_read_only(path, bytes, store)?;
        self.total += len;
        Ok(())
    }

    /// Approved modules have a separate count and byte budget. Some SHIORIs
    /// open a SAORI for reading before asking the guest loader to attach it.
    pub(crate) fn attach_library(
        &mut self,
        path: &str,
        bytes: Vec<u8>,
        store: &Store,
    ) -> Result<()> {
        ensure!(
            crate::dependencies::valid(&path.to_ascii_lowercase()),
            "invalid library path"
        );
        self.insert_read_only(path, bytes, store)
    }

    fn insert_read_only(&mut self, path: &str, bytes: Vec<u8>, store: &Store) -> Result<()> {
        let id = fold(path);
        ensure!(
            !self.names.contains_key(&id) && id != STATE && !store.reserved(&id),
            "duplicate dictionary"
        );
        let mut parent = String::new();
        for dir in path.split('/').take(path.matches('/').count()) {
            if !parent.is_empty() {
                parent.push('/');
            }
            parent.push_str(&fold(dir));
            ensure!(
                !self.items.contains_key(&parent) && parent != STATE && !store.reserved(&parent),
                "ambiguous read-only path"
            );
            self.names
                .entry(parent.clone())
                .or_insert_with(|| dir.to_owned());
        }
        self.names
            .insert(id.clone(), path.rsplit('/').next().unwrap().to_owned());
        self.items.insert(id, bytes);
        Ok(())
    }

    pub fn begin_shell(&mut self, bytes: Vec<u8>, store: &Store) {
        if !(1..=MAX_SHELL).contains(&bytes.len())
            || self.names.contains_key(SHELL)
            || self.items.contains_key(SHELL_DIR)
            || store.reserved(SHELL)
            || store.items.contains_key(SHELL)
            || store.items.contains_key(SHELL_DIR)
        {
            return;
        }
        self.shell = Some(Shell {
            bytes,
            failed: false,
        });
    }

    pub fn get(&self, key: &str) -> Option<&[u8]> {
        if key == SHELL {
            if let Some(shell) = &self.shell {
                return Some(&shell.bytes);
            }
        }
        self.items.get(key).map(Vec::as_slice)
    }

    pub fn info(&self, key: &str, store: &Store) -> Option<Info> {
        if key.is_empty() {
            return Some(Info {
                name: "Module".to_string(),
                size: 0,
                attr: 0x10,
            });
        }
        if let Some(data) = store.items.get(key) {
            return Some(Info {
                name: key.to_owned(),
                size: data.len(),
                attr: 0x20,
            });
        }
        if let Some(shell) = &self.shell {
            if key == SHELL {
                return Some(Info {
                    name: "descript.txt".into(),
                    size: shell.bytes.len(),
                    attr: 0x20,
                });
            }
            if key == SHELL_DIR && !self.names.contains_key(key) {
                return Some(Info {
                    name: "OurinShell".into(),
                    size: 0,
                    attr: 0x10,
                });
            }
        }
        let name = self.names.get(key)?.clone();
        Some(match self.get(key) {
            Some(bytes) => Info {
                name,
                size: bytes.len(),
                attr: 0x21,
            },
            None => Info {
                name,
                size: 0,
                attr: 0x10,
            },
        })
    }

    pub fn find(&self, pattern: &str, store: &Store) -> Vec<Info> {
        let (dir, stem) = pattern.rsplit_once('/').unwrap_or(("", pattern));
        self.names
            .keys()
            .map(String::as_str)
            .chain(store.items.keys().map(String::as_str))
            .chain(
                [SHELL_DIR, SHELL]
                    .into_iter()
                    .filter(|k| self.shell.is_some() && !self.names.contains_key(*k)),
            )
            .filter_map(|k| {
                let (parent, name) = k.rsplit_once('/').unwrap_or(("", k));
                if dir == parent && wildcard(stem, name) {
                    self.info(k, store)
                } else {
                    None
                }
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_explicit_descendants_can_be_read() {
        let mut files = Catalog::default();
        let store = Store::legacy(false, vec![]);
        files.attach("辞書/Case.DIC", vec![1, 2], &store).unwrap();
        for denied in [
            "辞書/case.dic",
            "../case.dic",
            "private/.secret.txt",
            "tmp/../file.txt",
            "a:secret.txt",
            "/foo.txt",
            "x.txt/ini",
            "x.dll",
            "values.dat",
            "a\\b.dic",
        ] {
            assert!(files.attach(denied, vec![], &store).is_err(), "{denied}");
        }
        assert_eq!(
            files.get(&key(r"C:\Ourin\Module\辞書\case.dic", false).unwrap()),
            Some(&[1, 2][..])
        );
        assert!(key(r"辞書\..\辞書\Case.dic", false).is_none());
        assert!(key(r"\\server\share", false).is_none());
        assert_eq!(files.find("*.*", &store)[0].attr, 0x10);
        assert_eq!(files.find("辞書/c?se.*", &store)[0].name, "Case.DIC");
        assert!(files.find("辞書/*.txt", &store).is_empty());
        files.attach("辞書/library.AYM", vec![3], &store).unwrap();
        assert_eq!(
            files.get(&key(r"辞書\Library.aym", false).unwrap()),
            Some(&[3][..])
        );
        assert!(files.attach("other.aym.dll", vec![], &store).is_err());
        files
            .attach("main.UKA", b"OnMenuExec".to_vec(), &store)
            .unwrap();
        assert_eq!(files.get("main.uka"), Some(&b"OnMenuExec"[..]));
        assert!(files.attach("extra.uka.exe", vec![], &store).is_err());
    }
}
