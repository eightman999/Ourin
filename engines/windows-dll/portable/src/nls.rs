//! Bounded, deterministic NLS subset for Japanese Win32 DLLs. No host locale,
//! files or environment variables are exposed to the guest.
use crate::vm::Vm;
use encoding_rs::{
    CoderResult, EncoderResult, Encoding, BIG5, EUC_JP, EUC_KR, GBK, ISO_2022_JP, SHIFT_JIS, UTF_8,
    WINDOWS_1252,
};
mod jis;

const LIMIT: usize = 16 * 1024 * 1024;
const INVALID_PARAMETER: u32 = 87;
const INSUFFICIENT_BUFFER: u32 = 122;
const INVALID_FLAGS: u32 = 1004;
const NO_TRANSLATION: u32 = 1113;
const JAPANESE: u32 = 0x0411;
const US: u32 = 0x0409;
const INVARIANT: u32 = 0x007f;
const USE_ACP: u32 = 0x4000_0000;

#[derive(Debug)]
enum Failure {
    Win(u32),
    Memory(anyhow::Error),
}
impl From<anyhow::Error> for Failure {
    fn from(e: anyhow::Error) -> Self {
        Self::Memory(e)
    }
}
type Result<T> = std::result::Result<T, Failure>;
type Args = [u64; 12];

// Keep Win32 and managed GetEncoding on the same closed set of converters.
// The Win32 pseudo-pages are resolved separately from explicit identifiers.
pub(crate) fn explicit_page(id: u32) -> Option<&'static Encoding> {
    match id {
        932 => Some(SHIFT_JIS),
        936 => Some(GBK),
        949 => Some(EUC_KR),
        950 => Some(BIG5),
        1252 => Some(WINDOWS_1252),
        20932 | 51932 => Some(EUC_JP),
        50220..=50222 => Some(ISO_2022_JP),
        65001 => Some(UTF_8),
        _ => None,
    }
}

fn page(id: u32) -> Result<&'static Encoding> {
    match id {
        0 | 1 | 3 => Ok(SHIFT_JIS), // ACP, OEMCP, THREAD_ACP
        _ => explicit_page(id).ok_or(Failure::Win(INVALID_PARAMETER)),
    }
}

fn locale(id: u32) -> Result<u32> {
    match id {
        0 | 0x400 | 0x800 | JAPANESE => Ok(JAPANESE),
        US | INVARIANT => Ok(id),
        _ => Err(Failure::Win(INVALID_PARAMETER)),
    }
}

fn ansi_page(id: u32, flags: u32) -> Result<&'static Encoding> {
    Ok(if locale(id)? == JAPANESE || flags & USE_ACP != 0 {
        SHIFT_JIS
    } else {
        WINDOWS_1252
    })
}

fn lead_ranges(cp: &'static Encoding) -> &'static [u8] {
    if cp == SHIFT_JIS {
        &[0x81, 0x9f, 0xe0, 0xfc]
    } else if cp == GBK || cp == BIG5 || cp == EUC_KR {
        &[0x81, 0xfe]
    } else {
        &[]
    }
}

fn cp_info(vm: &mut Vm, a: &Args) -> Result<usize> {
    if a[1] == 0 {
        return Err(Failure::Win(INVALID_PARAMETER));
    }
    let cp = page(a[0] as u32)?;
    let mut out = [0u8; 20]; // DWORD, 2-byte default, 12-byte lead ranges, padding
    let ranges = lead_ranges(cp);
    out[0] = if !ranges.is_empty() {
        2
    } else if cp == UTF_8 {
        4
    } else if cp == EUC_JP {
        3
    } else if cp == ISO_2022_JP {
        5
    } else {
        1
    };
    out[4] = b'?';
    out[6..6 + ranges.len()].copy_from_slice(ranges);
    vm.write(a[1], &out)?;
    Ok(1)
}

// Explicit lengths can contain embedded NULs. For -1 read raw units up to
// the terminator; Vm::string would decode prematurely and lose invalid bytes.
fn input(vm: &Vm, ptr: u64, count: u64, wide: bool, keep_nul: bool) -> Result<Vec<u8>> {
    let count = count as u32;
    let width = if wide { 2 } else { 1 };
    if ptr == 0 || (count == 0 && keep_nul) {
        return Err(Failure::Win(INVALID_PARAMETER));
    }
    if count != u32::MAX {
        if count as usize > LIMIT / width {
            return Err(Failure::Win(INVALID_PARAMETER));
        }
        let n = count as usize * width;
        ptr.checked_add(n as u64)
            .ok_or(Failure::Win(INVALID_PARAMETER))?;
        return Ok(if n == 0 { Vec::new() } else { vm.read(ptr, n)? });
    }
    let mut buf = Vec::with_capacity(256);
    while buf.len() < LIMIT {
        let pos = ptr
            .checked_add(buf.len() as u64)
            .ok_or(Failure::Win(INVALID_PARAMETER))?;
        let remaining = 4096 - (pos as usize & 4095);
        let n = (remaining / width * width)
            .max(width)
            .min(256)
            .min(LIMIT - buf.len());
        pos.checked_add(n as u64)
            .ok_or(Failure::Win(INVALID_PARAMETER))?;
        let chunk = vm.read(pos, n)?;
        if let Some(i) = chunk
            .chunks_exact(width)
            .position(|unit| unit.iter().all(|&b| b == 0))
        {
            buf.extend_from_slice(&chunk[..(i + usize::from(keep_nul)) * width]);
            return Ok(buf);
        }
        buf.extend_from_slice(&chunk);
    }
    Err(Failure::Win(INVALID_PARAMETER))
}

// Capacity and return value are in destination units, not always bytes.
fn output(vm: &mut Vm, dest: u64, capacity: u64, bytes: &[u8], wide: bool) -> Result<usize> {
    let width = if wide { 2 } else { 1 };
    let capacity = capacity as u32 as usize;
    let required = bytes.len() / width;
    if bytes.len() > LIMIT || capacity > LIMIT / width {
        return Err(Failure::Win(INVALID_PARAMETER));
    }
    if capacity != 0 {
        if dest == 0 {
            return Err(Failure::Win(INVALID_PARAMETER));
        }
        if capacity < required {
            return Err(Failure::Win(INSUFFICIENT_BUFFER));
        }
        vm.write(dest, bytes)?;
    }
    Ok(required)
}

fn wide_bytes(words: &[u16]) -> Vec<u8> {
    words.iter().flat_map(|v| v.to_le_bytes()).collect()
}

fn wide_units(bytes: &[u8]) -> Vec<u16> {
    bytes
        .chunks_exact(2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]))
        .collect()
}

fn decode(cp: &'static Encoding, bytes: &[u8], strict: bool) -> Result<Vec<u16>> {
    let mut units = vec![0; (bytes.len() + 2).min(LIMIT / 2)];
    let (status, _, written, malformed) = cp
        .new_decoder_without_bom_handling()
        .decode_to_utf16(bytes, &mut units, true);
    if malformed && strict {
        return Err(Failure::Win(NO_TRANSLATION));
    }
    if status != CoderResult::InputEmpty {
        return Err(Failure::Win(INSUFFICIENT_BUFFER));
    }
    units.truncate(written);
    Ok(units)
}

// encoding_rs's normal replacement is an HTML numeric entity. Win32 uses
// lpDefaultChar (or '?') and reports substitution through a separate BOOL.
fn encode(cp: &'static Encoding, units: &[u16], default: &[u8]) -> Result<(Vec<u8>, bool)> {
    let mut encoder = cp.new_encoder();
    // ISO-2022-JP may enter or leave a shifted state for every character.
    let width = if cp == ISO_2022_JP { 5 } else { 3 };
    let mut bytes = vec![0; (units.len() * width + 8).min(LIMIT)];
    let (pos, replaced) = encode_part(&mut encoder, units, &mut bytes, default, true)?;
    bytes.truncate(pos);
    Ok((bytes, replaced))
}

fn encode_part(
    encoder: &mut encoding_rs::Encoder,
    mut remaining: &[u16],
    bytes: &mut [u8],
    default: &[u8],
    last: bool,
) -> Result<(usize, bool)> {
    let mut pos = 0;
    let mut replaced = false;
    loop {
        let (status, read, written) =
            encoder.encode_from_utf16_without_replacement(remaining, &mut bytes[pos..], last);
        pos += written;
        remaining = &remaining[read..];
        match status {
            EncoderResult::InputEmpty => break,
            EncoderResult::OutputFull => return Err(Failure::Win(INSUFFICIENT_BUFFER)),
            EncoderResult::Unmappable(_) => {
                if read == 0 || pos + default.len() > bytes.len() {
                    return Err(Failure::Win(INSUFFICIENT_BUFFER));
                }
                bytes[pos..pos + default.len()].copy_from_slice(default);
                pos += default.len();
                replaced = true;
            }
        }
    }
    Ok((pos, replaced))
}

fn decode_page(id: u32, bytes: &[u8], strict: bool) -> Result<Vec<u16>> {
    if id == 50222 && bytes.contains(&0x0e) {
        return jis::decode_shifted(bytes, strict);
    }
    decode(page(id)?, bytes, strict)
}

fn encode_page(id: u32, units: &[u16], default: &[u8]) -> Result<(Vec<u8>, bool)> {
    if matches!(id, 50221 | 50222) && units.iter().any(jis::is_kana) {
        return jis::encode_kana(id, units, default);
    }
    encode(page(id)?, units, default)
}

// WC_NO_BEST_FIT_CHARS requests exact mappings. Even a successful encode
// can be lossy (e.g. U+00A5 to the CP932 byte for backslash). Check each
// non-ASCII scalar without allocating a temporary string for each character.
// This path only runs for the stateless legacy pages.
fn encode_exact(cp: &'static Encoding, units: &[u16], default: &[u8]) -> Result<(Vec<u8>, bool)> {
    let mut out = Vec::with_capacity(units.len());
    let mut replaced = false;
    for scalar in char::decode_utf16(units.iter().copied()) {
        let mut storage = [0u8; 8];
        let mapping = scalar.ok().and_then(|c| {
            if c.is_ascii() {
                storage[0] = c as u8;
                return Some(1);
            }
            let mut original = [0u16; 2];
            let input = c.encode_utf16(&mut original);
            let (status, _, n) =
                cp.new_encoder()
                    .encode_from_utf16_without_replacement(input, &mut storage, true);
            if status != EncoderResult::InputEmpty {
                return None;
            }
            let mut check = [0u16; 4];
            let (result, _, count, invalid) = cp
                .new_decoder_without_bom_handling()
                .decode_to_utf16(&storage[..n], &mut check, true);
            (!invalid && result == CoderResult::InputEmpty && check[..count] == *input).then_some(n)
        });
        let next = if let Some(n) = mapping {
            &storage[..n]
        } else {
            replaced = true;
            default
        };
        if out.len() + next.len() > LIMIT {
            return Err(Failure::Win(INSUFFICIENT_BUFFER));
        }
        out.extend_from_slice(next);
    }
    Ok((out, replaced))
}

pub(crate) fn managed_text(id: u32, bytes: &[u8]) -> Option<String> {
    let units = decode_page(id, bytes, true).ok()?;
    String::from_utf16(&units).ok()
}

pub(crate) fn managed_bytes(id: u32, text: &str) -> Option<Vec<u8>> {
    let units = text.encode_utf16().collect::<Vec<_>>();
    let (bytes, replaced) = encode_page(id, &units, b"?").ok()?;
    (!replaced).then_some(bytes)
}

/// LoadStringA counts buffer space in bytes, without splitting a DBCS pair.
pub(crate) fn ansi_prefix(units: &[u16], limit: usize) -> Option<Vec<u8>> {
    let (mut bytes, _) = encode_page(932, units, b"?").ok()?;
    if bytes.len() > limit {
        bytes.truncate(limit);
        if decode_page(932, &bytes, true).is_err() {
            bytes.pop();
        }
    }
    Some(bytes)
}

// WC_COMPOSITECHECK combines a base and its adjacent nonspacing mark
// only if that pair has a mapping in the target code page. WC_SEPCHARS
// otherwise preserves both inputs. Operate in place to bound guest data.
fn compose_pairs(cp: &'static Encoding, units: &mut Vec<u16>) {
    use unicode_normalization::char::{compose, is_combining_mark};
    let mut written = 0;
    for i in 0..units.len() {
        let unit = units[i];
        if written != 0 {
            let combined = char::from_u32(u32::from(unit))
                .filter(|&mark| is_combining_mark(mark))
                .and_then(|mark| compose(char::from_u32(units[written - 1] as u32)?, mark));
            if let Some(ch) = combined.filter(|c| c.len_utf16() == 1) {
                let (status, _, _) = cp.new_encoder().encode_from_utf16_without_replacement(
                    &[ch as u16],
                    &mut [0u8; 4],
                    true,
                );
                if status == EncoderResult::InputEmpty {
                    units[written - 1] = ch as u16;
                    continue;
                }
            }
        }
        units[written] = unit;
        written += 1;
    }
    units.truncate(written);
}

fn convert(vm: &mut Vm, a: &Args, from_wide: bool) -> Result<usize> {
    let cp = page(a[0] as u32)?;
    let flags = a[1] as u32;
    if a[2] == a[4] {
        return Err(Failure::Win(INVALID_PARAMETER));
    }
    if cp == ISO_2022_JP && flags != 0 {
        return Err(Failure::Win(INVALID_FLAGS));
    }
    if !from_wide {
        let allowed = if cp == UTF_8 { 8 } else { 1 | 8 }; // MB_PRECOMPOSED, MB_ERR_INVALID_CHARS
        if flags & !allowed != 0 {
            return Err(Failure::Win(INVALID_FLAGS));
        }
        let raw = input(vm, a[2], a[3], false, true)?;
        let units = decode_page(a[0] as u32, &raw, flags & 8 != 0)?;
        return output(vm, a[4], a[5], &wide_bytes(&units), true);
    }
    if cp == UTF_8 && (a[6] != 0 || a[7] != 0) {
        return Err(Failure::Win(INVALID_PARAMETER));
    }
    // Legacy CRT: WC_COMPOSITECHECK, optionally WC_SEPCHARS.
    let exact = cp != UTF_8 && flags & 0x400 != 0;
    let flags = if exact { flags & !0x400 } else { flags };
    let compose = cp != UTF_8 && matches!(flags, 0x200 | 0x220);
    if !compose && flags != 0 && !(cp == UTF_8 && flags == 0x80) {
        return Err(Failure::Win(INVALID_FLAGS));
    }
    let mut units = wide_units(&input(vm, a[2], a[3], true, true)?);
    if compose {
        compose_pairs(cp, &mut units);
    }
    if flags == 0x80 && char::decode_utf16(units.iter().copied()).any(|ch| ch.is_err()) {
        return Err(Failure::Win(NO_TRANSLATION));
    }
    let mut default = vec![b'?'];
    if a[6] != 0 {
        default = vm.read(a[6], 1)?;
        if lead_ranges(cp)
            .chunks_exact(2)
            .any(|r| (r[0]..=r[1]).contains(&default[0]))
        {
            default = vm.read(a[6], 2)?;
        }
    }
    let (bytes, replaced) = if exact {
        encode_exact(cp, &units, &default)?
    } else {
        encode_page(a[0] as u32, &units, &default)?
    };
    let n = output(vm, a[4], a[5], &bytes, false)?;
    if a[7] != 0 {
        vm.write(a[7], &u32::from(replaced).to_le_bytes())?;
    }
    Ok(n)
}

fn text(
    vm: &Vm,
    ptr: u64,
    count: u64,
    wide: bool,
    cp: &'static Encoding,
    keep_nul: bool,
) -> Result<Vec<u16>> {
    let raw = input(vm, ptr, count, wide, keep_nul)?;
    if wide {
        Ok(wide_units(&raw))
    } else {
        decode(cp, &raw, false)
    }
}

fn case_map(units: &mut [u16], upper: bool) {
    // Windows' simple case mapping preserves the UTF-16 unit count.
    for u in units {
        let Some(ch) = char::from_u32(*u as u32) else {
            continue;
        };
        let mapped = if upper {
            let mut iter = ch.to_uppercase();
            iter.next().filter(|_| iter.next().is_none())
        } else {
            let mut iter = ch.to_lowercase();
            iter.next().filter(|_| iter.next().is_none())
        };
        if let Some(c) = mapped.filter(|c| c.len_utf16() == 1) {
            *u = c as u16;
        }
    }
}

fn map_or_compare(vm: &mut Vm, a: &Args, wide: bool, compare: bool) -> Result<usize> {
    let flags = a[1] as u32;
    let cp = ansi_page(a[0] as u32, flags)?;
    let mode = flags & !USE_ACP;
    if compare {
        if mode & !1 != 0 {
            return Err(Failure::Win(INVALID_FLAGS));
        }
        let mut left = text(vm, a[2], a[3], wide, cp, false)?;
        let mut right = text(vm, a[4], a[5], wide, cp, false)?;
        if mode == 1 {
            case_map(&mut left, true);
            case_map(&mut right, true);
        }
        // Deterministic UTF-16 order, not full linguistic Windows collation.
        return Ok(match left.cmp(&right) {
            std::cmp::Ordering::Less => 1,
            std::cmp::Ordering::Equal => 2,
            std::cmp::Ordering::Greater => 3,
        });
    }
    if !matches!(mode, 0x100 | 0x200) {
        return Err(Failure::Win(INVALID_FLAGS));
    }
    let mut units = text(vm, a[2], a[3], wide, cp, true)?;
    case_map(&mut units, mode == 0x200);
    let bytes = if wide {
        wide_bytes(&units)
    } else {
        encode(cp, &units, b"?")?.0
    };
    output(vm, a[4], a[5], &bytes, wide)
}

fn ctype1(unit: u16) -> u16 {
    let Some(c) = char::from_u32(u32::from(unit)) else {
        return 0;
    };
    let mut mask = 0x200; // C1_DEFINED
    if c.is_uppercase() {
        mask |= 1;
    }
    if c.is_lowercase() {
        mask |= 2;
    }
    if c.is_ascii_digit() || ('０'..='９').contains(&c) {
        mask |= 4;
    }
    if c.is_whitespace() {
        mask |= 8;
    }
    if c.is_ascii_punctuation() || matches!(c, '、' | '。' | '「' | '」' | '！' | '？') {
        mask |= 16;
    }
    if c.is_control() {
        mask |= 32;
    }
    if matches!(c, ' ' | '\t' | '\u{3000}' | '\u{a0}') {
        mask |= 64;
    }
    if c.is_ascii_hexdigit() || matches!(c, '０'..='９' | 'Ａ'..='Ｆ' | 'ａ'..='ｆ') {
        mask |= 128;
    }
    if c.is_alphabetic() {
        mask |= 256;
    }
    mask
}

fn string_type(vm: &mut Vm, a: &Args, wide: bool) -> Result<usize> {
    // GetStringTypeA has an extra first parameter (LCID).
    let i = usize::from(!wide);
    let cp = if wide {
        SHIFT_JIS
    } else {
        ansi_page(a[0] as u32, 0)?
    };
    if a[i] as u32 != 1 {
        return Err(Failure::Win(INVALID_FLAGS));
    }
    if a[i + 3] == 0 || a[i + 1] == a[i + 3] {
        return Err(Failure::Win(INVALID_PARAMETER));
    }
    let units = text(vm, a[i + 1], a[i + 2], wide, cp, true)?;
    let flags: Vec<u8> = units
        .into_iter()
        .flat_map(|u| ctype1(u).to_le_bytes())
        .collect();
    vm.write(a[i + 3], &flags)?;
    Ok(1)
}

// Win32 numbers weekdays starting with Monday, regardless of the first
// weekday displayed by the calendar. A genitive month is identical for
// these two profiles (LOCALE_RETURN_GENITIVE_NAMES).
fn calendar_name(kind: u32, jp: bool) -> Option<String> {
    const JP: [&str; 7] = ["月", "火", "水", "木", "金", "土", "日"];
    const EN: [&str; 7] = [
        "Monday",
        "Tuesday",
        "Wednesday",
        "Thursday",
        "Friday",
        "Saturday",
        "Sunday",
    ];
    const MONTHS: [&str; 12] = [
        "January",
        "February",
        "March",
        "April",
        "May",
        "June",
        "July",
        "August",
        "September",
        "October",
        "November",
        "December",
    ];
    let (base, chars) = match kind {
        0x2a..=0x30 => (0x2a, 0),
        0x31..=0x37 => (0x31, 3),
        0x60..=0x66 => (0x60, 2),
        0x38..=0x4f => {
            let i = ((kind - 0x38) % 12) as usize;
            return Some(if jp {
                format!("{}月", i + 1)
            } else if kind < 0x44 {
                MONTHS[i].to_string()
            } else {
                MONTHS[i][..3].to_string()
            });
        }
        0x100e | 0x100f => return Some(String::new()),
        _ => return None,
    };
    let i = (kind - base) as usize;
    Some(match (jp, chars) {
        (true, 0) => format!("{}曜日", JP[i]),
        (true, _) => JP[i].to_string(),
        (false, 0) => EN[i].to_string(),
        (false, n) => EN[i][..n].to_string(),
    })
}

// LCType values from winnls.h. These are fixed guest profiles for the
// Gregorian calendar, not the host user's settings or a complete NLS database.
fn locale_bytes(id: u32, flags: u32, wide: bool) -> Result<Vec<u8>> {
    let jp = id == JAPANESE;
    let kind = flags & !0xf000_0000;
    if flags & 0x1000_0000 != 0 && !matches!(kind, 0x38..=0x4f | 0x100e | 0x100f) {
        return Err(Failure::Win(INVALID_FLAGS));
    }
    if id == INVARIANT && !matches!(kind, 1 | 9 | 0x0c | 0x0e..=0x12 | 0x50 | 0x51 | 0x1004) {
        return Err(Failure::Win(INVALID_FLAGS));
    }
    let number = match kind {
        1 | 9 => Some(id),
        5 | 10 => Some(if jp { 81 } else { 1 }),
        11 => Some(if jp { 932 } else { 437 }),
        0x0d => Some(u32::from(!jp)), // metric vs US
        0x11 => Some(2),
        0x12 | 0x1010 => Some(1),
        0x19 | 0x1a => Some(if jp { 0 } else { 2 }), // currency decimals
        0x1b => Some(0),                             // symbol before amount, no space
        0x1c => Some(1),                             // minus, symbol, amount
        0x21 | 0x22 => Some(if jp { 2 } else { 0 }), // YMD vs MDY
        0x23 | 0x26 | 0x27 | 0x1005 => Some(u32::from(jp)),
        0x24 => Some(1), // four-digit year
        0x25 | 0x55 | 0x57 => Some(0),
        0x52 | 0x53 => Some(3), // sign immediately before currency symbol
        0x54 | 0x56 => Some(1),
        0x1004 => Some(if jp { 932 } else { 1252 }),
        0x1009 => Some(1), // CAL_GREGORIAN
        0x100c => Some(6), // Sunday
        0x100d => Some(0), // week containing Jan 1
        _ => None,
    };
    if flags & 0x2000_0000 != 0 {
        let value = number.ok_or(Failure::Win(INVALID_FLAGS))?;
        return Ok(value.to_le_bytes().to_vec());
    }
    let text = match number {
        Some(value) if matches!(kind, 1 | 9) => format!("{value:04x}"),
        Some(value) => value.to_string(),
        None => locale_string(kind, jp)?,
    };
    let units: Vec<u16> = text.encode_utf16().chain([0]).collect();
    if wide {
        Ok(wide_bytes(&units))
    } else {
        Ok(encode(ansi_page(id, flags)?, &units, b"?")?.0)
    }
}

fn locale_string(kind: u32, jp: bool) -> Result<String> {
    if let Some(name) = calendar_name(kind, jp) {
        return Ok(name);
    }
    let (ja, en) = match kind {
        3 => ("JPN", "ENU"),
        0x0c | 0x0f | 0x17 => (",", ","),
        0x0e | 0x16 => (".", "."),
        0x10 | 0x18 => ("3;0", "3;0"),
        0x13 => ("0123456789", "0123456789"),
        0x14 => ("￥", "$"),
        0x15 => ("JPY", "USD"),
        0x1d => ("/", "/"),
        0x1e => (":", ":"),
        0x1f => ("yyyy/MM/dd", "M/d/yyyy"),
        0x20 => ("yyyy年M月d日 dddd", "dddd, MMMM d, yyyy"),
        0x28 => ("午前", "AM"),
        0x29 => ("午後", "PM"),
        0x50 => ("+", "+"),
        0x51 => ("-", "-"),
        0x59 => ("ja", "en"),
        0x5a => ("JP", "US"),
        0x5c => ("ja-JP", "en-US"),
        0x78 => ("M月d日", "MMMM d"),
        0x79 => ("H:mm", "h:mm tt"),
        0x1001 => ("Japanese", "English"),
        0x1002 => ("Japan", "United States"),
        0x1003 => ("H:mm:ss", "h:mm:ss tt"),
        0x1006 => ("yyyy年M月", "MMMM yyyy"),
        0x1007 => ("Japanese Yen", "US Dollar"),
        0x1008 => ("日本円", "US Dollar"),
        _ => return Err(Failure::Win(INVALID_FLAGS)),
    };
    Ok(if jp { ja } else { en }.to_string())
}

fn locale_info(vm: &mut Vm, a: &Args, wide: bool) -> Result<usize> {
    let id = locale(a[0] as u32)?;
    let bytes = locale_bytes(id, a[1] as u32, wide)?;
    output(vm, a[2], a[3], &bytes, wide)
}

pub fn dispatch(vm: &mut Vm, name: &str, a: &[u64; 12]) -> anyhow::Result<Option<(u64, usize)>> {
    let wide = name.ends_with('W');
    let (result, argc) = match name {
        "GetACP" | "GetOEMCP" => (Ok(932), 0),
        // The emulated Japanese locale uses the default sort order, so its
        // LCID and 16-bit LANGID have the same value. Never query the host.
        "GetUserDefaultLCID"
        | "GetSystemDefaultLCID"
        | "GetThreadLocale"
        | "GetUserDefaultLangID"
        | "GetSystemDefaultLangID" => (Ok(JAPANESE as usize), 0),
        "IsValidCodePage" => (Ok(usize::from(explicit_page(a[0] as u32).is_some())), 1),
        "IsValidLocale" => (
            Ok(usize::from(
                matches!(a[0] as u32, JAPANESE | US | INVARIANT) && matches!(a[1] as u32, 1 | 2),
            )),
            2,
        ),
        "GetCPInfo" => (cp_info(vm, a), 2),
        "MultiByteToWideChar" => (convert(vm, a, false), 6),
        "WideCharToMultiByte" => (convert(vm, a, true), 8),
        "CompareStringA" | "CompareStringW" => (map_or_compare(vm, a, wide, true), 6),
        "LCMapStringA" | "LCMapStringW" => (map_or_compare(vm, a, wide, false), 6),
        "GetStringTypeA" | "GetStringTypeW" => (string_type(vm, a, wide), if wide { 4 } else { 5 }),
        "GetLocaleInfoA" | "GetLocaleInfoW" => (locale_info(vm, a, wide), 4),
        _ => return Ok(None),
    };
    let ret = match result {
        Ok(value) => value as u64,
        Err(Failure::Win(code)) => {
            vm.last_error = code;
            0
        }
        Err(Failure::Memory(error)) => return Err(error),
    };
    Ok(Some((ret, argc)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_best_fit_rejects_aliases_but_preserves_exact_japanese() {
        let text: Vec<_> = "桜\\\u{00a5}\u{203e}\u{2212}\0".encode_utf16().collect();
        let (encoded, changed) = encode_exact(SHIFT_JIS, &text, b"!").unwrap();
        assert!(changed);
        assert_eq!(encoded, b"\x8d\xf7\\!!!\0");
        let direct: Vec<_> = "桜鈴 ｶﾅ".encode_utf16().collect();
        let encoded = encode_exact(SHIFT_JIS, &direct, b"?").unwrap();
        assert!(!encoded.1);
        assert_eq!(decode(SHIFT_JIS, &encoded.0, true).unwrap(), direct);
        assert_eq!(
            encode_exact(WINDOWS_1252, &direct[..2], b"_").unwrap(),
            (b"__".to_vec(), true)
        );
    }

    #[test]
    fn composite_check_preserves_unencodable_pairs() {
        let mut kana: Vec<u16> = "か\u{3099}ハ\u{309a}ガ\0".encode_utf16().collect();
        compose_pairs(SHIFT_JIS, &mut kana);
        assert_eq!(String::from_utf16(&kana).unwrap(), "がパガ\0");
        assert!(!encode(SHIFT_JIS, &kana, b"?").unwrap().1);

        let mut latin: Vec<u16> = "e\u{301}a\u{304}".encode_utf16().collect();
        compose_pairs(WINDOWS_1252, &mut latin);
        assert_eq!(String::from_utf16(&latin).unwrap(), "éa\u{304}");
        assert_eq!(
            encode(WINDOWS_1252, &latin, b"?").unwrap(),
            (b"\xe9a?".to_vec(), true)
        );
    }

    #[test]
    fn monetary_fields_are_terminated_and_use_the_requested_units() {
        assert_eq!(locale_bytes(JAPANESE, 0x14, false).unwrap(), b"\x81\x8f\0");
        assert_eq!(locale_bytes(JAPANESE, 0x14, true).unwrap(), b"\xe5\xff\0\0");
        assert_eq!(locale_bytes(US, 0x14, false).unwrap(), b"$\0");
        for (kind, ja, en) in [
            (0x15, "JPY", "USD"),
            (0x16, ".", "."),
            (0x17, ",", ","),
            (0x18, "3;0", "3;0"),
            (0x19, "0", "2"),
            (0x51, "-", "-"),
            (0x1f, "yyyy/MM/dd", "M/d/yyyy"),
            (0x1003, "H:mm:ss", "h:mm:ss tt"),
        ] {
            for (id, value) in [(JAPANESE, ja), (US, en)] {
                let expected = format!("{value}\0");
                assert_eq!(locale_bytes(id, kind, false).unwrap(), expected.as_bytes());
                let bytes = locale_bytes(id, kind, true).unwrap();
                assert_eq!(String::from_utf16(&wide_units(&bytes)).unwrap(), expected);
            }
        }
        for wide in [false, true] {
            assert_eq!(
                locale_bytes(US, 0x20000019, wide).unwrap(),
                2u32.to_le_bytes()
            );
            assert!(locale_bytes(US, 0x20000014, wide).is_err());
            assert!(locale_bytes(JAPANESE, 0x10000014, wide).is_err());
        }
    }

    #[test]
    fn weekday_and_month_ranges_are_monday_and_january_first() {
        assert_eq!(locale_string(0x2a, true).unwrap(), "月曜日");
        assert_eq!(locale_string(0x30, false).unwrap(), "Sunday");
        assert_eq!(locale_string(0x31, true).unwrap(), "月");
        assert_eq!(locale_string(0x37, false).unwrap(), "Sun");
        assert_eq!(locale_string(0x38, false).unwrap(), "January");
        assert_eq!(locale_string(0x43, true).unwrap(), "12月");
        assert_eq!(locale_string(0x44, true).unwrap(), "1月");
        assert_eq!(locale_string(0x4f, false).unwrap(), "Dec");
        assert_eq!(locale_bytes(US, 0x10000038, false).unwrap(), b"January\0");
        for kind in 0x2a..=0x4f {
            let ansi = locale_bytes(JAPANESE, kind, false).unwrap();
            let wide = locale_bytes(JAPANESE, kind, true).unwrap();
            assert_eq!(wide_bytes(&decode(SHIFT_JIS, &ansi, true).unwrap()), wide);
        }
    }

    #[test]
    fn cp932_and_utf8_preserve_internal_and_trailing_nuls() {
        let words: Vec<u16> = "日本\0語\0".encode_utf16().collect();
        let cp932 = b"\x93\xfa\x96\x7b\0\x8c\xea\0";
        assert_eq!(decode(SHIFT_JIS, cp932, true).unwrap(), words);
        assert_eq!(
            encode(SHIFT_JIS, &words, b"?").unwrap(),
            (cp932.to_vec(), false)
        );
        let utf8 = "日本\0語\0".as_bytes();
        assert_eq!(encode(UTF_8, &words, b"?").unwrap().0, utf8);
        assert_eq!(decode(UTF_8, utf8, true).unwrap(), words);
    }

    #[test]
    fn yaya_code_pages_and_jis_state_transitions() {
        for (id, s, bytes) in [
            (20932, "日本", &b"\xc6\xfc\xcb\xdc"[..]),
            (51932, "ｶﾅ", b"\x8e\xb6\x8e\xc5"),
            (50222, "日本", b"\x1b$BF|K\\\x1b(B"),
            (936, "中文", b"\xd6\xd0\xce\xc4"),
            (949, "한국", b"\xc7\xd1\xb1\xb9"),
            (950, "中文", b"\xa4\xa4\xa4\xe5"),
        ] {
            let cp = page(id).unwrap();
            let units: Vec<_> = s.encode_utf16().collect();
            assert_eq!(encode(cp, &units, b"?").unwrap(), (bytes.to_vec(), false));
            assert_eq!(decode(cp, bytes, true).unwrap(), units);
        }
        let alternating: Vec<_> = "A日".repeat(100).encode_utf16().collect();
        let (encoded, _) = encode(ISO_2022_JP, &alternating, b"?").unwrap();
        assert_eq!(encoded, b"A\x1b$BF|\x1b(B".repeat(100));
        assert_eq!(decode(ISO_2022_JP, &encoded, true).unwrap(), alternating);
        assert!(explicit_page(0).is_none());
        assert!(page(0).is_ok());
    }

    #[test]
    fn default_character_is_not_an_html_entity() {
        let words: Vec<u16> = "€日語!".encode_utf16().collect();
        assert_eq!(
            encode(WINDOWS_1252, &words, b"#").unwrap(),
            (b"\x80##!".to_vec(), true)
        );
        let words: Vec<u16> = "a😀い".encode_utf16().collect();
        assert_eq!(
            encode(SHIFT_JIS, &words, b"?").unwrap(),
            (b"a?\x82\xa2".to_vec(), true)
        );
    }

    #[test]
    fn malformed_input_is_rejected_in_strict_mode() {
        for cp in [SHIFT_JIS, UTF_8] {
            assert!(matches!(
                decode(cp, &[0x82], true),
                Err(Failure::Win(NO_TRANSLATION))
            ));
            assert_eq!(decode(cp, &[0x82], false).unwrap(), [0xfffd]);
        }
        assert!(page(999_999).is_err());
        assert!(locale(0x040c).is_err());
    }

    #[test]
    fn ctype_and_simple_mapping_preserve_utf16_width() {
        assert_eq!(ctype1(b'F' as u16), 0x381);
        assert_eq!(ctype1(b'9' as u16), 0x284);
        assert_eq!(ctype1(0), 0x220);
        assert_eq!(ctype1('語' as u16), 0x300);
        let mut words: Vec<u16> = "aｂ語ß".encode_utf16().collect();
        case_map(&mut words, true);
        assert_eq!(String::from_utf16(&words).unwrap(), "AＢ語ß");
        case_map(&mut words, false);
        assert_eq!(String::from_utf16(&words).unwrap(), "aｂ語ß");
    }
}
