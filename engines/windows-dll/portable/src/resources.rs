//! Guest-only PE resources. Directory offsets are relative to the resource
//! data directory; payload RVAs are relative to the image base (PE/COFF .rsrc).
use crate::image::Image;
use crate::vm::Vm;
use std::ops::Range;

const INVALID_HANDLE: u32 = 6;
const INVALID_PARAMETER: u32 = 87;
const NO_DATA: u32 = 1812;
const NO_TYPE: u32 = 1813;
const NO_NAME: u32 = 1814;
const NO_LANG: u32 = 1815;
const INDIRECT: u32 = 0x8000_0000;
const MAX_ENTRIES: usize = 8192;
const MAX_NAME_UNITS: usize = 1024;
type WinResult<T> = Result<T, u32>;

#[derive(Debug, PartialEq)]
enum Key {
    Id(u16),
    Name(String),
}

impl Key {
    fn from_text(s: &str) -> WinResult<Self> {
        if let Some(digits) = s.strip_prefix('#') {
            if !digits.bytes().all(|b| b.is_ascii_digit()) {
                return Err(INVALID_PARAMETER);
            }
            return digits
                .parse::<u16>()
                .map(Self::Id)
                .map_err(|_| INVALID_PARAMETER);
        }
        if s.encode_utf16().count() > MAX_NAME_UNITS {
            return Err(INVALID_PARAMETER);
        }
        Ok(Self::Name(s.to_uppercase()))
    }

    fn from_arg(vm: &Vm, ptr: u64, wide: bool) -> WinResult<Self> {
        if let Ok(id) = u16::try_from(ptr) {
            return Ok(Self::Id(id));
        }
        Self::from_text(&vm.string(ptr, wide).map_err(|_| INVALID_PARAMETER)?)
    }
}

enum Query {
    Find { kind: Key, name: Key },
    Info(u64),
    Data(u64),
}

#[derive(Debug, PartialEq)]
struct Resource {
    info: u64,
    data: u64,
    size: u64,
}

struct Table<'a> {
    bytes: &'a [u8],
    image: u64,
    start: u64,
    entries_left: usize,
    name_units_left: usize,
}

impl<'a> Table<'a> {
    fn new(bytes: &'a [u8], image: u64, start: u64) -> Self {
        Self {
            bytes,
            image,
            start,
            entries_left: MAX_ENTRIES,
            name_units_left: 65536,
        }
    }

    fn slice(&self, at: usize, length: usize) -> WinResult<&'a [u8]> {
        let end = at.checked_add(length).ok_or(NO_DATA)?;
        self.bytes.get(at..end).ok_or(NO_DATA)
    }

    fn word(&self, at: usize) -> WinResult<u32> {
        let bytes = self.slice(at, 4)?;
        Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn key(&mut self, raw: u32) -> WinResult<Key> {
        if raw & INDIRECT == 0 {
            return u16::try_from(raw).map(Key::Id).map_err(|_| NO_DATA);
        }
        let at = (raw & !INDIRECT) as usize;
        let size = self.slice(at, 2)?;
        let n = u16::from_le_bytes([size[0], size[1]]) as usize;
        if n > MAX_NAME_UNITS || at & 1 != 0 {
            return Err(NO_DATA);
        }
        self.name_units_left = self.name_units_left.checked_sub(n).ok_or(NO_DATA)?;
        let units = self
            .slice(at + 2, n * 2)?
            .chunks_exact(2)
            .map(|pair| u16::from_le_bytes([pair[0], pair[1]]));
        let text = char::decode_utf16(units)
            .collect::<Result<String, _>>()
            .map_err(|_| NO_DATA)?;
        Ok(Key::Name(text.to_uppercase()))
    }

    // Three fixed levels, with a cumulative work budget even when malformed
    // directories repeatedly reference the same child table.
    fn directory(&mut self, offset: usize, leaf: bool) -> WinResult<Vec<(Key, usize)>> {
        self.slice(offset, 16)?;
        let counts = self.word(offset + 12)?;
        let named = (counts & 0xffff) as usize;
        let count = named + (counts >> 16) as usize;
        self.entries_left = self.entries_left.checked_sub(count).ok_or(NO_DATA)?;
        self.slice(offset + 16, count * 8)?;
        let mut entries = Vec::with_capacity(count);
        for i in 0..count {
            let at = offset + 16 + i * 8;
            let key = self.word(at)?;
            let target = self.word(at + 4)?;
            if (key & INDIRECT != 0) != (i < named) || (target & INDIRECT != 0) == leaf {
                return Err(NO_DATA);
            }
            let child = (target & !INDIRECT) as usize;
            if child == 0 || child == offset {
                return Err(NO_DATA);
            }
            self.slice(child, 16)?;
            entries.push((self.key(key)?, child));
        }
        Ok(entries)
    }

    fn resource(&self, offset: usize) -> WinResult<Resource> {
        self.slice(offset, 16)?;
        let info = self.start.checked_add(offset as u64).ok_or(NO_DATA)?;
        let data = self
            .image
            .checked_add(u64::from(self.word(offset)?))
            .ok_or(NO_DATA)?;
        let size = u64::from(self.word(offset + 4)?);
        let relative = data.checked_sub(self.start).ok_or(NO_DATA)?;
        if relative >= self.bytes.len() as u64 || size > self.bytes.len() as u64 - relative {
            return Err(NO_DATA);
        }
        Ok(Resource { info, data, size })
    }

    // A guest can fabricate an address. Resolve every handle through the
    // actual tree, never by dereferencing a caller-supplied IMAGE_RESOURCE_DATA_ENTRY.
    fn lookup(&mut self, query: Query) -> WinResult<Resource> {
        let mut missing = NO_TYPE;
        for (kind, names) in self.directory(0, false)? {
            if matches!(&query, Query::Find { kind: expected, .. } if &kind != expected) {
                continue;
            }
            missing = NO_NAME;
            for (name, langs) in self.directory(names, false)? {
                if matches!(&query, Query::Find { name: expected, .. } if &name != expected) {
                    continue;
                }
                missing = NO_LANG;
                let mut best = None;
                let mut rank = u8::MAX;
                for (lang, offset) in self.directory(langs, true)? {
                    let Key::Id(lang) = lang else {
                        return Err(NO_DATA);
                    };
                    let resource = self.resource(offset)?;
                    match query {
                        Query::Info(handle) if handle == resource.info => return Ok(resource),
                        Query::Data(handle) if handle == resource.data => return Ok(resource),
                        Query::Find { .. } => {
                            let priority = match lang {
                                0 => 0,
                                0x0411 => 1,
                                0x0011 => 2,
                                0x0409 => 3,
                                _ => 4,
                            };
                            if priority < rank {
                                rank = priority;
                                best = Some(resource);
                            }
                        }
                        _ => {}
                    }
                }
                if let Some(found) = best {
                    return Ok(found);
                }
            }
        }
        Err(if matches!(query, Query::Find { .. }) {
            missing
        } else {
            INVALID_HANDLE
        })
    }
}

fn lookup(vm: &Vm, image: &Image, range: &Range<u64>, query: Query) -> WinResult<Resource> {
    let size = range.end.checked_sub(range.start).ok_or(NO_DATA)?;
    if range.start < image.base
        || !(16..=crate::MAX_FRAME as u64).contains(&size)
        || image
            .writable
            .iter()
            .any(|r| range.start < r.end && r.start < range.end)
    {
        return Err(NO_DATA);
    }
    let bytes = vm.read(range.start, size as usize).map_err(|_| NO_DATA)?;
    Table::new(&bytes, image.base, range.start).lookup(query)
}

fn find(vm: &Vm, range: &Range<u64>, name: &str, a: &[u64; 12]) -> WinResult<Resource> {
    let query = match name {
        "LockResource" | "FreeResource" => Query::Data(a[0]),
        _ if a[0] != 0 && a[0] != vm.image.base => return Err(INVALID_HANDLE),
        "FindResourceA" | "FindResourceW" => Query::Find {
            kind: Key::from_arg(vm, a[2], name.ends_with('W'))?,
            name: Key::from_arg(vm, a[1], name.ends_with('W'))?,
        },
        _ => Query::Info(a[1]),
    };
    lookup(vm, &vm.image, range, query)
}

/// RT_STRING holds 16 length-prefixed UTF-16 strings in each numbered block.
/// No entry is guaranteed to end with NUL, including the last one.
fn string_entry(block: &[u8], index: u16) -> WinResult<Range<usize>> {
    let mut at = 0;
    for i in 0..16 {
        let count = block.get(at..at + 2).ok_or(NO_DATA)?;
        let units = u16::from_le_bytes([count[0], count[1]]) as usize;
        at += 2;
        let end = at + 2 * units;
        if end > block.len() {
            return Err(NO_DATA);
        }
        if i == index {
            return Ok(at..end);
        }
        at = end;
    }
    Err(NO_NAME)
}

fn string_resource(vm: &Vm, module: u64, id: u16) -> WinResult<(u64, Vec<u8>)> {
    let image = if module == 0 || module == vm.image.base {
        &vm.image
    } else {
        vm.deps
            .active()
            .find(|m| m.base == module)
            .ok_or(INVALID_HANDLE)?
    };
    let range = image.resources.as_ref().ok_or(NO_DATA)?;
    let query = Query::Find {
        kind: Key::Id(6),
        name: Key::Id(1 + (id >> 4)),
    };
    let resource = lookup(vm, image, range, query)?;
    let block = vm
        .read(resource.data, resource.size as usize)
        .map_err(|_| NO_DATA)?;
    let entry = string_entry(&block, id & 15)?;
    Ok((resource.data + entry.start as u64, block[entry].to_vec()))
}

pub(crate) fn dialog_text(vm: &Vm, module: u64, id: u16) -> Option<String> {
    let (_, bytes) = string_resource(vm, module, id).ok()?;
    let units = bytes
        .chunks_exact(2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]));
    let value: String = char::decode_utf16(units).collect::<Result<_, _>>().ok()?;
    (!value.is_empty() && !value.contains('\0')).then_some(value)
}

pub(crate) fn load_string(vm: &mut Vm, a: &[u64; 12], wide: bool) -> anyhow::Result<u64> {
    let capacity = a[3] as i32;
    if capacity < 0 || (!wide && capacity == 0) || a[2] == 0 || a[1] as u32 > u16::MAX as u32 {
        vm.last_error = INVALID_PARAMETER;
        return Ok(0);
    }
    let (addr, mut bytes) = match string_resource(vm, a[0], a[1] as u16) {
        Ok(value) => value,
        Err(code) => {
            vm.last_error = code;
            return Ok(0);
        }
    };
    if capacity == 0 {
        // The pointer is inside the guest's read-only resource section.
        vm.write_ptr(a[2], addr)?;
        return Ok((bytes.len() / 2) as u64);
    }
    let limit = capacity as usize - 1;
    let count = if wide {
        bytes.truncate(limit * 2);
        let len = bytes.len() / 2;
        bytes.extend_from_slice(&[0, 0]);
        len
    } else {
        let units: Vec<_> = bytes
            .chunks_exact(2)
            .map(|b| u16::from_le_bytes([b[0], b[1]]))
            .collect();
        bytes = crate::nls::ansi_prefix(&units, limit)
            .ok_or_else(|| anyhow::anyhow!("invalid ANSI resource"))?;
        let len = bytes.len();
        bytes.push(0);
        len
    };
    vm.write(a[2], &bytes)?;
    Ok(count as u64)
}

pub fn invoke(vm: &mut Vm, name: &str, a: &[u64; 12]) -> anyhow::Result<Option<(u64, usize)>> {
    let argc = match name {
        "FindResourceA" | "FindResourceW" => 3,
        "LoadResource" | "SizeofResource" => 2,
        "LockResource" | "FreeResource" => 1,
        _ => return Ok(None),
    };
    let result = vm
        .image
        .resources
        .as_ref()
        .ok_or(NO_DATA)
        .and_then(|range| find(vm, range, name, a));
    let value = match result {
        Ok(r) => match name {
            "FindResourceA" | "FindResourceW" => r.info,
            "SizeofResource" => r.size,
            "FreeResource" => 0, // already mapped, no release
            _ => r.data,
        },
        Err(code) => {
            vm.last_error = code;
            u64::from(name == "FreeResource")
        }
    };
    Ok(Some((value, argc)))
}

#[cfg(test)]
mod tests {
    use super::*;

    const IMAGE: u64 = 0x1_8000_0000;
    const ROOT: u64 = IMAGE + 0x2000;

    #[test]
    fn rt_string_cannot_consume_the_next_resource() {
        let block = [0, 0, 2, 0, 65, 0, 66, 0, 1, 0, 65];
        assert_eq!(string_entry(&block, 0), Ok(2..2));
        assert_eq!(string_entry(&block, 1), Ok(4..8));
        assert_eq!(string_entry(&block, 2), Err(NO_DATA));
        assert_eq!(string_entry(&[255, 255], 0), Err(NO_DATA));
        assert_eq!(string_entry(&[0; 32], 15), Ok(32..32));
        assert_eq!(string_entry(&[0; 34], 16), Err(NO_NAME));
    }

    fn put(bytes: &mut [u8], offset: usize, value: u32) {
        bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
    }

    // RCDATA #7, with neutral, en-US and ja-JP leaves. Data RVAs and
    // directory offsets deliberately have distinct bases.
    fn fixture() -> Vec<u8> {
        let mut b = vec![0; 204];
        for (dir, id, next) in [(0, 10, 32), (32, 7, 64)] {
            put(&mut b, dir + 12, 1 << 16);
            put(&mut b, dir + 16, id);
            put(&mut b, dir + 20, INDIRECT | next);
        }
        put(&mut b, 76, 3 << 16);
        for (i, lang) in [0, 0x0409, 0x0411].into_iter().enumerate() {
            let info = 104 + 16 * i;
            put(&mut b, 80 + i * 8, lang);
            put(&mut b, 84 + i * 8, info as u32);
            put(&mut b, info, 0x2000 + 160 + i as u32 * 4);
            put(&mut b, info + 4, 4);
        }
        b
    }

    fn find(b: &[u8], name: Key) -> WinResult<Resource> {
        Table::new(b, IMAGE, ROOT).lookup(Query::Find {
            kind: Key::Id(10),
            name,
        })
    }

    #[test]
    fn languages_and_handle_kinds() {
        let mut b = fixture();
        let neutral = find(&b, Key::from_text("#7").unwrap()).unwrap();
        assert_eq!(
            neutral,
            Resource {
                info: ROOT + 104,
                data: ROOT + 160,
                size: 4
            }
        );
        for query in [Query::Info(neutral.info), Query::Data(neutral.data)] {
            assert_eq!(Table::new(&b, IMAGE, ROOT).lookup(query).unwrap(), neutral);
        }
        for query in [
            Query::Info(neutral.data),
            Query::Data(neutral.info),
            Query::Info(ROOT + 108),
            Query::Data(neutral.data + 1),
            Query::Data(u64::MAX),
        ] {
            assert_eq!(
                Table::new(&b, IMAGE, ROOT).lookup(query),
                Err(INVALID_HANDLE)
            );
        }
        put(&mut b, 80, 0x0407);
        assert_eq!(find(&b, Key::Id(7)).unwrap().data, ROOT + 168);
        put(&mut b, 96, 0x0412);
        assert_eq!(find(&b, Key::Id(7)).unwrap().data, ROOT + 164);
    }

    #[test]
    fn unicode_names_and_missing_identifiers() {
        let mut b = fixture();
        put(&mut b, 44, 1);
        put(&mut b, 48, INDIRECT | 180);
        let utf16: Vec<u8> = "栞Ab".encode_utf16().flat_map(u16::to_le_bytes).collect();
        b[180..182].copy_from_slice(&3u16.to_le_bytes());
        b[182..188].copy_from_slice(&utf16);
        let key = || Key::from_text("栞aB").unwrap();
        assert_eq!(find(&b, key()).unwrap().size, 4);
        assert_eq!(find(&b, Key::Id(7)), Err(NO_NAME));
        assert_eq!(Key::from_text("#65536"), Err(INVALID_PARAMETER));
        assert_eq!(Key::from_text("#-1"), Err(INVALID_PARAMETER));
        put(&mut b, 76, 0);
        assert_eq!(find(&b, key()), Err(NO_LANG));
        put(&mut b, 16, 20);
        assert_eq!(find(&b, key()), Err(NO_TYPE));
    }

    #[test]
    fn malformed_resource_tables_are_bounded() {
        for (at, corrupt) in [
            (12, 0xffff_0000), // oversized ID count
            (20, u32::MAX),    // directory outside .rsrc
            (20, INDIRECT),    // cyclic directory
            (84, INDIRECT),    // expects a leaf
            (84, 200),         // truncated data entry
            (104, 0x1000),     // payload before .rsrc
            (104, 0x20cc),     // payload beyond .rsrc
            (108, u32::MAX),   // payload extends outside .rsrc
        ] {
            let mut b = fixture();
            put(&mut b, at, corrupt);
            assert_eq!(find(&b, Key::Id(7)), Err(NO_DATA), "offset {at}");
        }
        assert_eq!(find(&[0; 15], Key::Id(7)), Err(NO_DATA));
    }
}
