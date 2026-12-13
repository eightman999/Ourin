//! Synchronous byte ranges for one approved guest database. SQLite uses
//! lock bytes well beyond EOF. These ranges allocate no file contents and
//! are never used for host file locks.
use crate::vm::Vm;
use anyhow::{ensure, Result};
use std::ops::Range;

pub(super) fn pair(low: u64, high: u64) -> u64 {
    u64::from(low as u32) | (high << 32)
}

/// Read only the offset from a synchronous OVERLAPPED. No event or host IO.
pub(super) fn offset(vm: &Vm, at: u64) -> Result<u64> {
    let width = if vm.image.is64 { 8 } else { 4 };
    let data = vm.read(at, 3 * width + 8)?;
    ensure!(
        data[2 * width + 8..].iter().all(|&b| b == 0),
        "asynchronous database event"
    );
    Ok(u64::from_le_bytes(
        data[2 * width..2 * width + 8].try_into()?,
    ))
}

struct Lock {
    owner: u64,
    bytes: Range<u64>,
    exclusive: bool,
}

#[derive(Default)]
pub(super) struct Locks(Vec<Lock>);

impl Locks {
    pub(super) fn update(
        &mut self,
        owner: u64,
        start: u64,
        len: u64,
        acquire: bool,
        exclusive: bool,
    ) -> Result<(), u32> {
        if len == 0 {
            return Err(87);
        }
        let bytes = start..start.checked_add(len).ok_or(87u32)?;
        if acquire {
            if self.0.len() >= 128 {
                return Err(36);
            }
            if self.0.iter().any(|l| {
                l.bytes.start < bytes.end
                    && bytes.start < l.bytes.end
                    && (exclusive || (l.exclusive && l.owner != owner))
            }) {
                return Err(33);
            }
            self.0.push(Lock {
                owner,
                bytes,
                exclusive,
            });
        } else {
            let i = self
                .0
                .iter()
                .position(|l| l.owner == owner && l.bytes == bytes)
                .ok_or(158u32)?;
            self.0.remove(i);
        }
        Ok(())
    }

    pub(super) fn close(&mut self, owner: u64) {
        self.0.retain(|l| l.owner != owner);
    }

    pub(super) fn denied(&self, owner: u64, pos: usize, len: usize, write: bool) -> bool {
        len > 0
            && self.0.iter().any(|l| {
                l.bytes.start < (pos + len) as u64
                    && (pos as u64) < l.bytes.end
                    && if l.exclusive { l.owner != owner } else { write }
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges_are_per_handle_and_shared_locks_do_not_allow_writes() {
        let mut locks = Locks::default();
        assert_eq!(locks.update(1, u64::MAX, 2, true, false), Err(87));
        locks.update(1, 50, 10, true, true).unwrap();
        assert!(!locks.denied(2, 49, 1, true));
        assert!(locks.denied(2, 49, 2, false));
        assert!(!locks.denied(1, 50, 10, true));
        assert_eq!(locks.update(2, 50, 1, true, false), Err(33));
        locks.update(1, 50, 10, true, false).unwrap();
        assert!(locks.denied(1, 50, 10, true));
        locks.update(1, 50, 10, false, false).unwrap();
        assert!(!locks.denied(2, 50, 1, false));
        assert!(locks.denied(2, 50, 1, true));
        assert_eq!(locks.update(2, 50, 10, false, false), Err(158));
        locks.close(1);
        assert!(!locks.denied(2, 50, 10, true));
        locks.update(1, 1 << 30, 512, true, false).unwrap();
        assert_eq!(locks.update(2, 1 << 30, 10, true, true), Err(33));
    }
}
