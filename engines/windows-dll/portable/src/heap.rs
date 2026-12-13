//! Guest addresses only. Keep allocation sizes separate from the rounded extent:
//! UKADOC replies must never read allocator padding or another live buffer.
use std::collections::{BTreeMap, BTreeSet};

pub const BASE: u64 = 0x4000_0000;
pub const SIZE: u64 = 96 * 1024 * 1024;
const MAX_BLOCKS: usize = 131_072;

pub struct Heap {
    max_blocks: usize,
    allocated: BTreeMap<u64, u64>,
    free: BTreeMap<u64, u64>,
    by_size: BTreeSet<(u64, u64)>,
}

fn aligned(n: u64) -> u64 {
    (n.max(1) + 15) & !15
}

impl Heap {
    pub fn new(shared: bool) -> Self {
        Self {
            // A SHIORI and its SAORI parse both dictionaries in this same
            // heap. Allow a second set of small allocations, never more bytes.
            max_blocks: if shared { 2 * MAX_BLOCKS } else { MAX_BLOCKS },
            allocated: BTreeMap::new(),
            free: BTreeMap::from([(BASE, SIZE)]),
            by_size: BTreeSet::from([(SIZE, BASE)]),
        }
    }

    fn available(&mut self, addr: u64, bytes: u64) {
        self.free.insert(addr, bytes);
        self.by_size.insert((bytes, addr));
    }

    pub fn alloc(&mut self, bytes: u64) -> Option<u64> {
        if bytes > SIZE || self.allocated.len() >= self.max_blocks {
            return None;
        }
        let required = aligned(bytes);
        // Dictionary parsing allocates many small strings. Index by length
        // as well as address to avoid scanning every hole on each request.
        let &(room, addr) = self.by_size.range((required, 0)..).next()?;
        self.by_size.remove(&(room, addr));
        self.free.remove(&addr);
        if room > required {
            self.available(addr + required, room - required);
        }
        self.allocated.insert(addr, bytes);
        Some(addr)
    }

    pub fn size(&self, addr: u64) -> Option<u64> {
        self.allocated.get(&addr).copied()
    }

    pub fn release(&mut self, addr: u64) -> bool {
        let Some(bytes) = self.allocated.remove(&addr) else {
            return false;
        };
        let mut start = addr;
        let mut end = addr + aligned(bytes);
        if let Some(right) = self.free.remove(&end) {
            self.by_size.remove(&(right, end));
            end += right;
        }
        if let Some((&left, &size)) = self.free.range(..addr).next_back() {
            if left + size == addr {
                self.free.remove(&left);
                self.by_size.remove(&(size, left));
                start = left;
            }
        }
        self.available(start, end - start);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_lengths_and_reuse() {
        let mut heap = Heap::new(false);
        let p = heap.alloc(1).unwrap();
        let q = heap.alloc(18).unwrap();
        assert_eq!(heap.size(p), Some(1));
        assert_eq!(heap.size(q), Some(18));
        assert_eq!(heap.size(q + 1), None);
        assert!(heap.release(p) && !heap.release(p));
        assert_eq!(heap.alloc(u64::MAX), None);
        assert!(heap.release(q));
        assert_eq!(heap.alloc(SIZE), Some(BASE));
        assert_eq!(heap.alloc(1), None);
    }

    #[test]
    fn sharing_adds_small_blocks_but_not_address_space() {
        let mut heap = Heap::new(true);
        assert_eq!(heap.max_blocks, 2 * MAX_BLOCKS);
        assert_eq!(Heap::new(false).max_blocks, MAX_BLOCKS);
        assert_eq!(heap.alloc(SIZE), Some(BASE));
        assert_eq!(heap.alloc(1), None);
    }
}
