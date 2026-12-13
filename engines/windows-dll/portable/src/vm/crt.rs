//! Byte-oriented MSVCRT subset. All addresses and allocations belong to the guest.
use super::Vm;
use anyhow::{bail, ensure, Context, Result};
use std::cmp::Ordering;
use time::{OffsetDateTime, UtcOffset};

const STRING_LIMIT: usize = 1024 * 1024;
const ERRNO: u64 = super::TEB + 0x2400;
const LOCALE: u64 = super::TEB + 0x2410;
const LOCAL_TM: u64 = super::TEB + 0x2420;

fn count(n: u64) -> Result<usize> {
    ensure!(n <= crate::MAX_FRAME as u64, "CRT transfer limit");
    Ok(n as usize)
}

// Keep raw bytes, including malformed text and unpaired Windows wchar_t units.
// Stop before an unmapped page after NUL. strncmp also permits a nonterminated
// buffer when its supplied bound is reached.
fn string(vm: &Vm, addr: u64, unit: usize, bound: Option<usize>) -> Result<Vec<u8>> {
    let limit = bound.unwrap_or(STRING_LIMIT).min(STRING_LIMIT);
    let mut bytes = Vec::new();
    while bytes.len() < limit {
        let p = addr
            .checked_add(bytes.len() as u64)
            .context("CRT address overflow")?;
        let page = 4096 - (p as usize & 4095);
        let n = (limit - bytes.len()).min((page / unit * unit).max(unit));
        let block = vm.read(p, n)?;
        let end = block
            .chunks_exact(unit)
            .position(|c| c.iter().all(|&b| b == 0));
        let used = end.map_or(n, |i| i * unit);
        bytes.try_reserve(used)?;
        bytes.extend_from_slice(&block[..used]);
        if end.is_some() {
            return Ok(bytes);
        }
    }
    ensure!(bound == Some(limit), "unterminated or oversized CRT string");
    Ok(bytes)
}

fn comparison(order: Ordering) -> u64 {
    match order {
        Ordering::Less => u32::MAX as u64,
        Ordering::Equal => 0,
        Ordering::Greater => 1,
    }
}

// Linear even for a guest supplying repeated, nearly matching prefixes.
fn find(text: &[u8], needle: &[u8]) -> Result<Option<usize>> {
    if needle.is_empty() {
        return Ok(Some(0));
    }
    if needle.len() > text.len() {
        return Ok(None);
    }
    let mut prefix = Vec::new();
    prefix.try_reserve_exact(needle.len())?;
    prefix.push(0usize);
    let mut j = 0;
    for &b in &needle[1..] {
        while j > 0 && b != needle[j] {
            j = prefix[j - 1];
        }
        j += usize::from(b == needle[j]);
        prefix.push(j);
    }
    j = 0;
    for (i, &b) in text.iter().enumerate() {
        while j > 0 && b != needle[j] {
            j = prefix[j - 1];
        }
        j += usize::from(b == needle[j]);
        if j == needle.len() {
            return Ok(Some(i + 1 - j));
        }
    }
    Ok(None)
}

fn atoi(bytes: &[u8]) -> Result<u64> {
    let mut iter = bytes
        .iter()
        .copied()
        .skip_while(|c| matches!(c, b' ' | 9..=13))
        .peekable();
    let negative = iter.peek() == Some(&b'-');
    if negative || iter.peek() == Some(&b'+') {
        iter.next();
    }
    let mut value = 0i32;
    for c in iter.take_while(u8::is_ascii_digit) {
        let digit = i32::from(c - b'0');
        value = value
            .checked_mul(10)
            .and_then(|v| v.checked_add(if negative { -digit } else { digit }))
            .context("CRT atoi overflow")?;
    }
    Ok(value as u32 as u64)
}

// The table and its non-null targets must belong to the same loaded guest
// image. Snapshot the list before allowing any initializer to run.
fn init_table(vm: &mut Vm, start: u64, end: u64, check: bool) -> Result<u64> {
    let width = vm.width();
    let length = end.checked_sub(start).context("inverted CRT table")?;
    ensure!(
        !vm.in_callback && length <= 1024 * width && length.is_multiple_of(width),
        "invalid CRT table"
    );
    if length == 0 {
        return Ok(0);
    }
    let module = std::iter::once(&vm.image)
        .chain(vm.deps.active())
        .find(|image| {
            image
                .pages
                .iter()
                .any(|(range, _)| range.contains(&start) && end <= range.end)
        })
        .context("CRT table outside module")?;
    let mut targets = Vec::new();
    for word in vm
        .read(start, length as usize)?
        .chunks_exact(width as usize)
    {
        let mut value = [0; 8];
        value[..word.len()].copy_from_slice(word);
        let addr = u64::from_le_bytes(value);
        if addr == 0 {
            continue;
        }
        ensure!(
            module.executable.iter().any(|r| r.contains(&addr)),
            "invalid CRT initializer"
        );
        targets.push(addr);
    }
    vm.in_callback = true;
    let mut result = 0;
    for addr in targets {
        let r = vm.nested_call(addr, &[])? as u32;
        if check && r != 0 {
            result = r;
            break;
        }
    }
    vm.in_callback = false;
    Ok(u64::from(result))
}

// strtok modifies its own buffer. Scan only as far as the next delimiter and
// keep the continuation as a guest address, never a host slice.
fn tokenize(vm: &mut Vm, start: u64, separators: u64) -> Result<u64> {
    let mut delimiter = [false; 256];
    for ch in string(vm, separators, 1, None)? {
        delimiter[ch as usize] = true;
    }
    let mut pos = if start == 0 { vm.token_next } else { start };
    vm.token_next = 0;
    if pos == 0 {
        return Ok(0);
    }
    let mut first = 0;
    let mut remaining = STRING_LIMIT;
    while remaining > 0 {
        let n = remaining.min(512).min(4096 - (pos as usize & 4095));
        for ch in vm.read(pos, n)? {
            if ch == 0 {
                return Ok(first);
            }
            if !delimiter[ch as usize] {
                if first == 0 {
                    first = pos;
                }
            } else if first != 0 {
                vm.write(pos, &[0])?;
                vm.token_next = pos.checked_add(1).context("CRT token overflow")?;
                return Ok(first);
            }
            pos = pos.checked_add(1).context("CRT token overflow")?;
        }
        remaining -= n;
    }
    bail!("oversized CRT token")
}

pub(super) fn invoke(vm: &mut Vm, name: &str, a: &[u64; 12]) -> Result<u64> {
    let (p, q, n) = (a[0], a[1], a[2]);
    let address = |index: Option<usize>| match index {
        Some(i) => p.checked_add(i as u64).context("CRT pointer overflow"),
        None => Ok(0),
    };
    match name {
        "_lock" | "_unlock" => {
            // MSVCRT stream and initialization locks are recursive on this
            // one guest thread. They never refer to Darwin locks.
            let depth = vm
                .crt_locks
                .get_mut(p as u32 as usize)
                .context("invalid CRT lock")?;
            *depth = if name == "_lock" {
                depth.checked_add(1)
            } else {
                depth.checked_sub(1)
            }
            .context("invalid CRT lock depth")?;
            Ok(0)
        }
        "getenv" => Ok(0), // the emulated process has no environment
        "time" | "_time32" | "_time64" => {
            let wide = name == "_time64" || (name == "time" && vm.image.is64);
            ensure!(
                !wide || vm.image.is64,
                "64-bit time return on a 32-bit guest"
            );
            let now = OffsetDateTime::now_utc().unix_timestamp();
            let seconds = if !wide && i32::try_from(now).is_err() {
                -1
            } else {
                now
            };
            if p != 0 {
                vm.write(p, &seconds.to_le_bytes()[..if wide { 8 } else { 4 }])?;
            }
            Ok(seconds as u64)
        }
        "localtime" | "_localtime32" | "_localtime64" => {
            let wide = name == "_localtime64" || (name == "localtime" && vm.image.is64);
            let stamp = if wide {
                i64::from_le_bytes(vm.read(p, 8)?.as_slice().try_into()?)
            } else {
                i64::from(vm.word(p)? as i32)
            };
            if !(0..=32535215999).contains(&stamp) {
                vm.write_u32(ERRNO, 22)?;
                return Ok(0);
            }
            let t = OffsetDateTime::from_unix_timestamp(stamp)?
                .to_offset(UtcOffset::from_hms(9, 0, 0)?);
            let fields = [
                t.second() as i32,
                t.minute() as i32,
                t.hour() as i32,
                t.day() as i32,
                t.month() as i32 - 1,
                t.year() - 1900,
                t.weekday().number_days_from_sunday() as i32,
                t.ordinal() as i32 - 1,
                0,
            ];
            vm.write(
                LOCAL_TM,
                &fields
                    .into_iter()
                    .flat_map(i32::to_le_bytes)
                    .collect::<Vec<_>>(),
            )?;
            Ok(LOCAL_TM)
        }
        "_errno" => Ok(ERRNO),
        "fflush" => {
            // There are no open CRT streams. A null pointer flushes all
            // (zero) streams. Individual stream pointers are invalid.
            if p == 0 {
                return Ok(0);
            }
            vm.write_u32(ERRNO, 9)?; // EBADF
            Ok(u32::MAX as u64)
        }
        // The guest has no command processor. Do not even read a command
        // argument. Report ENOENT for both the availability check and calls.
        "system" => {
            vm.write_u32(ERRNO, 2)?;
            Ok(if p == 0 { 0 } else { u32::MAX as u64 })
        }
        "freopen_s" if p != 0 && string(vm, q, 1, None)?.eq_ignore_ascii_case(b"CONOUT$") => {
            vm.write_ptr(p, 0)?;
            vm.write_u32(ERRNO, 13)?;
            Ok(13) // EACCES, never attach a guest console to the IPC pipes
        }
        "setlocale" => {
            if p as u32 > 5 || (q != 0 && !matches!(string(vm, q, 1, None)?.as_slice(), b"" | b"C"))
            {
                return Ok(0);
            }
            vm.write(LOCALE, b"C\0")?;
            Ok(LOCALE)
        }
        "mbstowcs" => {
            // Single-byte C locale, independent of the Mac user's locale.
            if p != 0 && n == 0 {
                return Ok(0);
            }
            let text = string(vm, q, 1, if p == 0 { None } else { Some(n as usize) })?;
            if p != 0 {
                let mut wide = Vec::with_capacity((text.len() + 1) * 2);
                for &ch in &text {
                    wide.extend_from_slice(&[ch, 0]);
                }
                if (text.len() as u64) < n {
                    wide.extend_from_slice(&[0, 0]);
                }
                vm.write(p, &wide)?;
            }
            Ok(text.len() as u64)
        }
        "strtok" => tokenize(vm, p, q),
        "_initterm" | "_initterm_e" => init_table(vm, p, q, name == "_initterm_e"),
        "malloc" => vm.alloc(p, false),
        "_msize" => vm.heap.size(p).context("unknown CRT allocation"),
        "calloc" => match p.checked_mul(q) {
            Some(bytes) if bytes <= vm.invalid() => vm.alloc(bytes, true),
            _ => Ok(0),
        },
        "realloc" if p == 0 => vm.alloc(q, false),
        "realloc" if q != 0 => {
            ensure!(vm.heap.size(p).is_some(), "invalid CRT realloc");
            vm.realloc(p, q, false)
        }
        "free" | "realloc" => {
            ensure!(p == 0 || vm.heap.release(p), "invalid CRT free");
            Ok(0)
        }
        "_strdup" => {
            let bytes = string(vm, p, 1, None)?;
            vm.buffer(&bytes)
        }
        "strlen" => Ok(string(vm, p, 1, None)?.len() as u64),
        "wcslen" => Ok((string(vm, p, 2, None)?.len() / 2) as u64),
        "strchr" | "strrchr" => {
            let bytes = string(vm, p, 1, None)?;
            let b = q as u8;
            address(if b == 0 {
                Some(bytes.len())
            } else if name == "strchr" {
                bytes.iter().position(|&v| v == b)
            } else {
                bytes.iter().rposition(|&v| v == b)
            })
        }
        "strxfrm" => {
            // In the C locale collation follows unsigned byte order.
            let mut data = string(vm, q, 1, None)?;
            let length = data.len() as u64;
            if n > length {
                data.push(0);
                vm.write(p, &data)?;
            }
            Ok(length)
        }
        "strcspn" => {
            let mut reject = [false; 256];
            for c in string(vm, q, 1, None)? {
                reject[c as usize] = true;
            }
            let text = string(vm, p, 1, None)?;
            Ok(text
                .iter()
                .position(|&b| reject[b as usize])
                .unwrap_or(text.len()) as u64)
        }
        "strcmp" | "strncmp" | "strcoll" => {
            let bound = if name == "strncmp" {
                Some(count(n)?)
            } else {
                None
            };
            Ok(comparison(
                string(vm, p, 1, bound)?.cmp(&string(vm, q, 1, bound)?),
            ))
        }
        "strstr" => address(find(&string(vm, p, 1, None)?, &string(vm, q, 1, None)?)?),
        "memcpy" | "memmove" => {
            let bytes = vm.read(q, count(n)?)?;
            vm.write(p, &bytes)?;
            Ok(p)
        }
        "memcmp" => {
            let length = count(n)?;
            Ok(comparison(vm.read(p, length)?.cmp(&vm.read(q, length)?)))
        }
        "memchr" => address(vm.read(p, count(n)?)?.iter().position(|&v| v == q as u8)),
        "memset" => {
            let length = count(n)?;
            let mut bytes = Vec::new();
            bytes.try_reserve_exact(length)?;
            bytes.resize(length, q as u8);
            vm.write(p, &bytes)?;
            Ok(p)
        }
        "atoi" => atoi(&string(vm, p, 1, None)?),
        "_beginthread" | "_beginthreadex" => bail!("guest worker threads are unsupported"),
        _ => bail!("unsupported MSVCRT call"),
    }
}
