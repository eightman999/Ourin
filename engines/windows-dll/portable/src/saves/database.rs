//! The guest runs its own SQLite. The host only passes an opaque frame
//! between runs and never hands these untrusted pages to a SQL library.
use super::{Kind, Store, DIGEST, MAX_STATE};
use anyhow::{ensure, Context, Result};
use sha2::{Digest, Sha256};

impl Store {
    pub fn is_database(&self) -> bool {
        matches!(self.kind, Kind::Database { .. })
    }

    pub fn database_dirty(&self) -> bool {
        self.is_database() && (self.modified || self.failed)
    }

    pub fn database(name: &str, state: &[u8]) -> Result<Self> {
        let stem = name
            .strip_suffix(".db")
            .context("invalid guest database extension")?;
        ensure!(
            (1..=64).contains(&stem.len())
                && stem.as_bytes()[0].is_ascii_alphanumeric()
                && stem.bytes().all(|b| b.is_ascii_lowercase()
                    || b.is_ascii_digit()
                    || matches!(b, b'_' | b'-')),
            "invalid guest database name"
        );
        let mut store = Self::legacy(false, vec![]);
        store.kind = Kind::Database {
            name: name.to_owned(),
            journal: format!("{name}-journal"),
        };
        if !state.is_empty() {
            ensure!(
                (4 + 512 + DIGEST..=MAX_STATE).contains(&state.len()) && state.starts_with(b"ODB1"),
                "invalid guest database frame"
            );
            let (body, digest) = state.split_at(state.len() - DIGEST);
            ensure!(
                &Sha256::digest(body)[..] == digest && valid_database(&body[4..]),
                "corrupt guest database"
            );
            store.items.insert(name.to_owned(), body[4..].to_vec());
        }
        Ok(store)
    }

    pub fn database_file(&self, key: &str) -> bool {
        matches!(&self.kind,Kind::Database{name,..} if key==name)
    }

    pub(super) fn database_snapshot(&self) -> Vec<u8> {
        let Kind::Database { name, journal } = &self.kind else {
            return vec![];
        };
        let Some(data) = self.items.get(name) else {
            return vec![];
        };
        if !self.modified
            || self.failed
            || self.items.contains_key(journal)
            || !valid_database(data)
        {
            return vec![];
        }
        let mut bytes = b"ODB1".to_vec();
        bytes.extend_from_slice(data);
        bytes.extend_from_slice(&Sha256::digest(&bytes));
        bytes
    }
}

// SQLite 3 rollback-journal files only. Reject partial pages, WAL mode,
// invalid page counts and oversized snapshots even on a normal unload.
fn valid_database(data: &[u8]) -> bool {
    if !(512..=MAX_STATE - 4 - DIGEST).contains(&data.len())
        || !data.starts_with(b"SQLite format 3\0")
        || data[18..20] != [1, 1]
    {
        return false;
    }
    let page = match u16::from_be_bytes([data[16], data[17]]) {
        1 => 65536,
        value if value >= 512 && value.is_power_of_two() => usize::from(value),
        _ => return false,
    };
    let pages = u32::from_be_bytes(data[28..32].try_into().unwrap()) as usize;
    data.len().is_multiple_of(page) && data.len() / page == pages
}

#[cfg(test)]
mod tests {
    use super::*;

    const NAME: &str = "letters.db";
    const JOURNAL: &str = "letters.db-journal";

    fn sample(size: usize) -> Store {
        let mut store = Store::database(NAME, &[]).unwrap();
        store.truncate(NAME);
        let page = store.resize(NAME, size).unwrap();
        page[..16].copy_from_slice(b"SQLite format 3\0");
        let encoded = if size == 65536 { 1u16 } else { size as u16 };
        page[16..18].copy_from_slice(&encoded.to_be_bytes());
        page[18..20].copy_from_slice(&[1, 1]);
        page[28..32].copy_from_slice(&1u32.to_be_bytes());
        store
    }

    #[test]
    fn plugin_database_only_allows_its_own_virtual_files() {
        for bad in [
            "a",
            "../a.db",
            "x/y.db",
            "x\\y.db",
            "x:y.db",
            "a.db\0",
            "_x.db",
            "a.a.db",
            "file.db-journal",
            "私.db",
            "UPPER.DB",
        ] {
            assert!(Store::database(bad, &[]).is_err(), "{bad}");
        }
        let mut store = Store::database(NAME, &[]).unwrap();
        assert!(store.allows(NAME) && store.allows(JOURNAL));
        for bad in [
            "letters.db-wal",
            "letters.db-shm",
            "other.db",
            "values.dat",
            "yaya_variable.cfg",
        ] {
            assert!(!store.allows(bad));
        }
        for tail in ["", "-journal", "-shm", "-wal"] {
            assert!(store.reserved(&format!("{NAME}{tail}/text.txt")));
        }
        assert!(!store.reserved("other.db/dict.txt"));
        assert_eq!(store.delete(NAME), Err(5));
        assert_eq!(store.rename(NAME, "other.db", true), Err(5));
    }

    #[test]
    fn snapshot_requires_clean_shutdown_and_a_complete_rollback_database() {
        for size in [512, 4096, 32768, 65536] {
            let mut store = sample(size);
            let saved = store.snapshot();
            assert_eq!(saved.len(), size + 36);
            assert!(saved.starts_with(b"ODB1SQLite format 3\0"));
            let pristine = Store::database(NAME, &saved).unwrap();
            assert_eq!(pristine.items, store.items);
            assert!(pristine.snapshot().is_empty() && !pristine.database_dirty());
            let mut broken = saved.clone();
            broken[55] ^= 1;
            assert!(Store::database(NAME, &broken).is_err());
            store.truncate(JOURNAL);
            assert!(store.snapshot().is_empty());
            store.delete(JOURNAL).unwrap();
            assert_eq!(store.snapshot(), saved);
            store.invalidate();
            assert!(store.snapshot().is_empty() && store.database_dirty());
        }
        for (index, value) in [(0, 0), (17, 4), (18, 2), (19, 2), (31, 2)] {
            let mut store = sample(512);
            store.items.get_mut(NAME).unwrap()[index] = value;
            assert!(store.snapshot().is_empty());
        }
    }

    #[test]
    fn database_and_journal_share_a_quota_and_account_for_frame_bytes() {
        let mut store = sample(512);
        assert_eq!(store.resize(NAME, MAX_STATE - 35), Err(112));
        assert!(store.snapshot().is_empty());
        let mut store = sample(4096);
        store.truncate(JOURNAL);
        assert_eq!(store.resize(JOURNAL, MAX_STATE - 4095), Err(112));
        store.delete(JOURNAL).unwrap();
        assert!(store.snapshot().is_empty());
    }
}
