//! Ephemeral guest files. A SHIORI can persist an OSV1 frame, a plugin can
//! persist an ODB1 frame. No guest path is serialized or opened on the host.
mod database;
use crate::catalog::STATE;
use anyhow::{ensure, Result};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

pub const MAX_STATE: usize = 4 * 1024 * 1024;
const MAGIC: &[u8; 4] = b"OSV1";
const DIGEST: usize = 32;
const TEMP: &str = "satori_savedata.tmp";
// Wire IDs start at one. Never reorder or reuse them.
const SLOTS: [&str; 10] = [
    "yaya_variable.cfg",
    "yaya_variable.cfg.ays",
    "aya_variable.cfg",
    "aya_variable.cfg.ays",
    "aya5_variable.cfg",
    "aya5_variable.cfg.ays",
    "satori_savedata.sat",
    "satori_savedata.txt",
    "satori_savebackup.sat",
    "satori_savebackup.txt",
];

#[derive(PartialEq, Eq)]
enum Kind {
    None,
    Shared,
    Yaya,
    Satori,
    Database { name: String, journal: String },
}

pub struct Store {
    kind: Kind,
    pub items: BTreeMap<String, Vec<u8>>,
    modified: bool,
    failed: bool,
    backup_staged: bool,
    rotating: Option<&'static str>,
}

impl Store {
    pub fn legacy(shared: bool, bytes: Vec<u8>) -> Self {
        let mut items = BTreeMap::new();
        if shared && !bytes.is_empty() {
            items.insert(STATE.into(), bytes);
        }
        Self {
            kind: if shared { Kind::Shared } else { Kind::None },
            items,
            modified: false,
            failed: false,
            backup_staged: false,
            rotating: None,
        }
    }

    pub fn shiori(file: &str, bytes: &[u8]) -> Result<Self> {
        let mut store = Self::legacy(false, vec![]);
        store.kind = match file.to_ascii_lowercase().as_str() {
            "yaya.dll" | "aya.dll" | "aya5.dll" => Kind::Yaya,
            "satori.dll" | "satoriya.dll" => Kind::Satori,
            _ => anyhow::bail!("unsupported save module"),
        };
        if bytes.is_empty() {
            return Ok(store);
        }
        ensure!(
            (4 + DIGEST + 6..=MAX_STATE).contains(&bytes.len()) && bytes.starts_with(MAGIC),
            "invalid save header"
        );
        let (body, digest) = bytes.split_at(bytes.len() - DIGEST);
        ensure!(&Sha256::digest(body)[..] == digest, "invalid save checksum");
        let mut rest = &body[4..];
        let mut previous = 0;
        while !rest.is_empty() {
            ensure!(rest.len() >= 5, "truncated save slot");
            let id = rest[0] as usize;
            ensure!(id > previous && id <= SLOTS.len(), "invalid save slot");
            let name = SLOTS[id - 1];
            let len = u32::from_le_bytes(rest[1..5].try_into()?) as usize;
            ensure!(
                store.allows(name) && len > 0 && len <= rest.len() - 5,
                "invalid save content"
            );
            store.items.insert(name.into(), rest[5..5 + len].to_vec());
            rest = &rest[5 + len..];
            previous = id;
        }
        ensure!(store.has_primary(), "missing primary save");
        Ok(store)
    }

    pub fn is_shiori(&self) -> bool {
        matches!(self.kind, Kind::Yaya | Kind::Satori)
    }
    pub fn is_shared(&self) -> bool {
        self.kind == Kind::Shared
    }

    pub fn allows(&self, key: &str) -> bool {
        match &self.kind {
            Kind::None => false,
            Kind::Shared => key == STATE,
            Kind::Yaya => SLOTS[..6].contains(&key),
            Kind::Satori => SLOTS[6..].contains(&key) || key == TEMP,
            Kind::Database { name, journal } => key == name || key == journal,
        }
    }

    pub fn reserved(&self, path: &str) -> bool {
        let first = path.split('/').next().unwrap_or_default();
        if let Kind::Database { name, .. } = &self.kind {
            return self.allows(first)
                || matches!(first.strip_prefix(name.as_str()), Some("-wal" | "-shm"));
        }
        self.is_shiori() && self.allows(first)
    }

    fn has_primary(&self) -> bool {
        match self.kind {
            Kind::Yaya => !self.items.is_empty(),
            Kind::Satori => SLOTS[6..8].iter().any(|&key| self.items.contains_key(key)),
            _ => false,
        }
    }

    pub fn invalidate(&mut self) {
        self.failed = true;
    }

    pub fn truncate(&mut self, key: &str) {
        self.items.insert(key.into(), Vec::new());
        self.modified = true;
    }

    pub fn resize(&mut self, key: &str, len: usize) -> Result<&mut Vec<u8>, u32> {
        let others: usize = self
            .items
            .iter()
            .filter(|(k, _)| k.as_str() != key)
            .map(|(_, v)| v.len())
            .sum();
        if len > MAX_STATE - others || (self.database_file(key) && len > MAX_STATE - 4 - DIGEST) {
            self.invalidate();
            return Err(112); // ERROR_DISK_FULL
        }
        let data = self.items.get_mut(key).ok_or(6u32)?;
        data.resize(len, 0);
        self.modified = true;
        Ok(data)
    }

    // Only a rollback journal or Satori backup may be removed. A current
    // save cannot be dropped. Temporary files never appear on the wire.
    pub fn delete(&mut self, key: &str) -> Result<(), u32> {
        if let Kind::Database { journal, .. } = &self.kind {
            if key != journal {
                return Err(5);
            }
            self.items.remove(key).ok_or(2u32)?;
            return Ok(());
        }
        if self.kind != Kind::Satori || !SLOTS[8..].contains(&key) || self.rotating.is_some() {
            return Err(5);
        }
        self.items.remove(key).ok_or(2u32)?;
        self.backup_staged = true;
        Ok(())
    }

    fn backup_source(&self, from: &str, to: &str) -> Option<&'static str> {
        if self.kind != Kind::Satori || self.rotating.is_some() {
            return None;
        }
        match (from, to) {
            ("satori_savedata.sat", "satori_savebackup.sat") => Some(SLOTS[6]),
            ("satori_savedata.txt", "satori_savebackup.txt") => Some(SLOTS[7]),
            _ => None,
        }
    }

    pub fn backup(&mut self, from: &str, to: &str, fail_if_exists: bool) -> Result<(), u32> {
        self.backup_source(from, to).ok_or(5u32)?;
        let source = self.items.get(from).ok_or(2u32)?;
        if fail_if_exists && self.items.contains_key(to) {
            return Err(80); // ERROR_FILE_EXISTS
        }
        if source.is_empty() {
            return Err(13); // An incomplete primary cannot replace a valid backup.
        }
        let others: usize = self
            .items
            .iter()
            .filter(|(k, _)| k.as_str() != to)
            .map(|(_, v)| v.len())
            .sum();
        if source.len() > MAX_STATE - others {
            self.invalidate();
            return Err(112);
        }
        // Like deleting an old backup, staging a backup alone does not publish
        // a new blob. The subsequent primary replacement completes the save.
        self.items.insert(to.to_owned(), source.clone());
        self.backup_staged = true;
        Ok(())
    }

    pub fn rename(&mut self, from: &str, to: &str, replace: bool) -> Result<(), u32> {
        if self.kind != Kind::Satori {
            return Err(5);
        }
        let next = if from == TEMP
            && SLOTS[6..8].contains(&to)
            && self.rotating.is_none_or(|pending| pending == to)
        {
            None
        } else {
            Some(self.backup_source(from, to).ok_or(5u32)?)
        };
        if !replace && self.items.contains_key(to) {
            return Err(183);
        }
        let data = self.items.remove(from).ok_or(2u32)?;
        self.items.insert(to.to_owned(), data);
        self.rotating = next;
        self.modified = true;
        Ok(())
    }

    pub fn shiori_pending(&self) -> bool {
        self.is_shiori()
            && (self.modified
                || self.failed
                || self.backup_staged
                || self.rotating.is_some()
                || self.items.contains_key(TEMP))
    }

    // No publishable bytes. The caller distinguishes unchanged and failed saves.
    pub fn snapshot(&self) -> Vec<u8> {
        if self.is_database() {
            return self.database_snapshot();
        }
        if !self.modified
            || self.failed
            || !self.has_primary()
            || self.rotating.is_some()
            || self.items.contains_key(TEMP)
        {
            return vec![];
        }
        let mut bytes = MAGIC.to_vec();
        for (i, &name) in SLOTS.iter().enumerate() {
            if let Some(data) = self.items.get(name) {
                if data.is_empty() || bytes.len() + 5 + data.len() + DIGEST > MAX_STATE {
                    return vec![];
                }
                bytes.push((i + 1) as u8);
                bytes.extend_from_slice(&(data.len() as u32).to_le_bytes());
                bytes.extend_from_slice(data);
            }
        }
        bytes.extend_from_slice(&Sha256::digest(&bytes));
        bytes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set(store: &mut Store, key: &str, data: &[u8]) {
        assert!(store.allows(key));
        store.truncate(key);
        store.resize(key, data.len()).unwrap().copy_from_slice(data);
    }

    #[test]
    fn module_and_slot_allowlists_are_disjoint() {
        for dll in [
            "YAYA.DLL",
            "aya.dll",
            "aya5.dll",
            "satori.dll",
            "SATORIYA.dll",
        ] {
            let store = Store::shiori(dll, &[]).unwrap();
            let satori = dll.to_ascii_lowercase().starts_with("satori");
            for (i, slot) in SLOTS.iter().enumerate() {
                assert_eq!(store.allows(slot), satori == (i >= 6));
            }
            assert_eq!(store.allows(TEMP), satori);
            assert!(!store.allows(STATE));
        }
        for dll in ["other.dll", "../yaya.dll", "yaya.dll.dll", "satori.dll "] {
            assert!(Store::shiori(dll, &[]).is_err());
        }
    }

    fn frame(slots: &[u8]) -> Vec<u8> {
        let mut bytes = MAGIC.to_vec();
        bytes.extend_from_slice(slots);
        bytes.extend_from_slice(&Sha256::digest(&bytes));
        bytes
    }

    #[test]
    fn canonical_slots_and_checksum_are_checked_before_load() {
        let mut store = Store::shiori("yaya.dll", &[]).unwrap();
        set(&mut store, SLOTS[5], b"b");
        set(&mut store, SLOTS[0], b"a");
        let mut blob = store.snapshot();
        assert_eq!(blob, frame(&[1, 1, 0, 0, 0, b'a', 6, 1, 0, 0, 0, b'b']));
        let restored = Store::shiori("yaya.dll", &blob).unwrap();
        assert_eq!(store.items, restored.items);
        assert!(restored.snapshot().is_empty());
        assert!(Store::shiori("satori.dll", &blob).is_err());
        blob[9] ^= 1;
        assert!(Store::shiori("yaya.dll", &blob).is_err());
        for slots in [
            &[0, 1, 0, 0, 0, 1][..],
            &[11, 1, 0, 0, 0, 1],
            &[1, 0, 0, 0, 0, 1],
            &[1, 255, 255, 255, 255, 1],
            &[1, 1, 0, 0, 0, 1, 2],
            &[1, 1, 0, 0, 0, 1, 1, 1, 0, 0, 0, 2],
            &[2, 1, 0, 0, 0, 1, 1, 1, 0, 0, 0, 2],
        ] {
            assert!(Store::shiori("yaya.dll", &frame(slots)).is_err());
        }
        assert!(Store::shiori("satori.dll", &frame(&[9, 1, 0, 0, 0, 1])).is_err());
    }

    #[test]
    fn only_complete_satori_rotations_are_published() {
        for (data, backup) in [(SLOTS[6], SLOTS[8]), (SLOTS[7], SLOTS[9])] {
            let mut s = Store::shiori("satori.dll", &[]).unwrap();
            let mut previous = None;
            for payload in [b"a", b"b", b"c"] {
                set(&mut s, TEMP, payload);
                assert!(s.snapshot().is_empty());
                let _ = s.delete(backup);
                let _ = s.rename(data, backup, false);
                assert!(s.snapshot().is_empty());
                s.rename(TEMP, data, false).unwrap();
                let blob = s.snapshot();
                assert!(!blob.is_empty());
                s = Store::shiori("satori.dll", &blob).unwrap();
                assert_eq!(s.items[data], payload);
                assert_eq!(s.items.get(backup), previous.as_ref());
                assert!(!s.items.contains_key(TEMP));
                previous = Some(payload.to_vec());
            }
        }
    }

    #[test]
    fn copy_then_replace_retains_exact_previous_save() {
        for (data, backup) in [(SLOTS[6], SLOTS[8]), (SLOTS[7], SLOTS[9])] {
            let mut s = Store::shiori("satoriya.dll", &[]).unwrap();
            set(&mut s, data, b"first");
            s.backup(data, backup, true).unwrap();
            set(&mut s, data, b"current");
            let mut s = Store::shiori("satori.dll", &s.snapshot()).unwrap();
            assert_eq!(s.backup(data, backup, true), Err(80));
            assert_eq!(s.items[backup], b"first");
            s.backup(data, backup, false).unwrap();
            assert!(s.snapshot().is_empty());
            set(&mut s, TEMP, b"next");
            s.rename(TEMP, data, true).unwrap();
            let restored = Store::shiori("satori.dll", &s.snapshot()).unwrap();
            assert_eq!(restored.items[data], b"next");
            assert_eq!(restored.items[backup], b"current");
        }
    }

    #[test]
    fn incomplete_or_oversize_copy_does_not_replace_backup() {
        let mut s = Store::shiori("satori.dll", &[]).unwrap();
        let (data, backup) = (SLOTS[7], SLOTS[9]);
        set(&mut s, backup, b"keep");
        s.truncate(data);
        assert_eq!(s.backup(data, backup, false), Err(13));
        s.resize(data, MAX_STATE / 2 + 1).unwrap();
        assert_eq!(s.backup(data, backup, false), Err(112));
        assert_eq!(s.items[backup], b"keep");
        assert!(s.snapshot().is_empty());
        for mut other in [
            Store::legacy(true, vec![1]),
            Store::shiori("aya.dll", &[]).unwrap(),
        ] {
            assert_eq!(other.backup(data, backup, false), Err(5));
        }
    }

    #[test]
    fn satori_replace_keeps_the_previous_generation_as_backup() {
        for (data, backup) in [(SLOTS[6], SLOTS[8]), (SLOTS[7], SLOTS[9])] {
            let mut s = Store::shiori("satori.dll", &[]).unwrap();
            set(&mut s, data, b"current");
            set(&mut s, backup, b"older");
            let old_blob = s.snapshot();
            let mut s = Store::shiori("satori.dll", &old_blob).unwrap();
            assert_eq!(s.rename(TEMP, data, true), Err(2));
            assert_eq!(s.items[data], b"current");
            set(&mut s, TEMP, b"new");
            assert_eq!(s.rename(data, backup, false), Err(183));
            assert_eq!(s.items[backup], b"older");
            s.rename(data, backup, true).unwrap();
            assert!(s.snapshot().is_empty());
            let wrong_slot = if data == SLOTS[6] { SLOTS[7] } else { SLOTS[6] };
            assert_eq!(s.rename(TEMP, wrong_slot, true), Err(5));
            assert!(s.snapshot().is_empty());
            s.rename(TEMP, data, true).unwrap();
            let restored = Store::shiori("satori.dll", &s.snapshot()).unwrap();
            assert_eq!(restored.items[data], b"new");
            assert_eq!(restored.items[backup], b"current");
            s.truncate(TEMP);
            s.rename(TEMP, data, true).unwrap();
            assert!(s.snapshot().is_empty());
        }
    }

    #[test]
    fn oversize_and_empty_writes_never_replace_a_save() {
        let mut s = Store::shiori("aya.dll", &[]).unwrap();
        set(&mut s, SLOTS[2], b"first");
        s.truncate(SLOTS[2]);
        assert!(s.snapshot().is_empty());
        s.resize(SLOTS[2], MAX_STATE - DIGEST - 9).unwrap();
        assert_eq!(s.snapshot().len(), MAX_STATE);
        s.resize(SLOTS[2], MAX_STATE - DIGEST - 8).unwrap();
        assert!(s.snapshot().is_empty());
        set(&mut s, SLOTS[2], b"partial");
        s.truncate(SLOTS[3]);
        assert_eq!(s.resize(SLOTS[3], MAX_STATE), Err(112));
        set(&mut s, SLOTS[3], b"retry");
        assert!(s.snapshot().is_empty());
    }
}
