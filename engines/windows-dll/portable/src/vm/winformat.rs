//! Bounded USER32 wsprintf. Guest pointers and format strings are never
//! passed to a host formatting function or interpreted as host addresses.
use super::{encode, Vm};
use anyhow::{bail, ensure, Context, Result};
use std::{iter::Peekable, str::Chars};

const LIMIT: usize = 1024;

fn number(input: &mut Peekable<Chars<'_>>) -> Result<usize> {
    let mut n = 0;
    while let Some(c) = input.next_if(|c| c.is_ascii_digit()) {
        n = n * 10 + (c as usize - '0' as usize);
        ensure!(n < LIMIT, "wsprintf field too large");
    }
    Ok(n)
}

fn format(
    pattern: &str,
    args: &[u64],
    wide: bool,
    is64: bool,
    read: impl Fn(u64, bool) -> Result<String>,
) -> Result<Vec<u8>> {
    let mut args = args.iter();
    let mut input = pattern.chars().peekable();
    let mut result = String::new();
    let unit = if wide { 2 } else { 1 };
    while let Some(c) = input.next() {
        ensure!(result.len() < LIMIT * 3, "wsprintf output too large");
        if c != '%' || input.next_if_eq(&'%').is_some() {
            result.push(c);
            continue;
        }
        let left = input.next_if_eq(&'-').is_some();
        let alternate = input.next_if_eq(&'#').is_some();
        let zero = input.next_if_eq(&'0').is_some();
        let width = number(&mut input)?;
        let precision = if input.next_if_eq(&'.').is_some() {
            Some(number(&mut input)?)
        } else {
            None
        };
        let size = input.next_if(|c| matches!(c, 'h' | 'l' | 'I'));
        let kind = input.next().context("incomplete wsprintf field")?;
        let arg = *args.next().context("wsprintf argument limit")?;
        let mut prefix = "";
        let mut value = String::new();
        let count;
        if matches!(kind, 's' | 'S' | 'c' | 'C') {
            let source_wide = match size {
                Some('h') => false,
                Some('l') => true,
                None => wide != kind.is_ascii_uppercase(),
                _ => bail!("unsupported wsprintf string modifier"),
            };
            let text = if matches!(kind, 's' | 'S') {
                read(arg, source_wide)?
            } else if source_wide {
                char::from_u32(arg as u16 as u32)
                    .context("invalid WCHAR")?
                    .to_string()
            } else {
                encoding_rs::SHIFT_JIS
                    .decode_without_bom_handling_and_without_replacement(&[arg as u8])
                    .context("invalid CHAR")?
                    .into_owned()
            };
            // Precision and width count destination code units, not UTF-8 bytes.
            let mut units = 0;
            for ch in text.chars() {
                let n = if wide {
                    ch.len_utf16()
                } else {
                    encode(ch.encode_utf8(&mut [0; 4]), false).len()
                };
                if ch == '\0' || units + n > precision.unwrap_or(usize::MAX) {
                    break;
                }
                units += n;
                ensure!(units * unit < LIMIT, "wsprintf string too long");
                value.push(ch);
            }
            count = units;
        } else {
            let unsigned = match size {
                Some('h') => arg as u16 as u64,
                Some('I') if is64 => arg,
                _ => arg as u32 as u64,
            };
            let digits = match kind {
                'd' | 'i' => {
                    let signed = if size == Some('h') {
                        arg as i16 as i64
                    } else {
                        arg as i32 as i64
                    };
                    if signed < 0 {
                        prefix = "-";
                    }
                    signed.unsigned_abs().to_string()
                }
                'u' => unsigned.to_string(),
                'x' | 'X' => {
                    if kind == 'X' {
                        if alternate {
                            prefix = "0X";
                        }
                        format!("{unsigned:X}")
                    } else {
                        if alternate {
                            prefix = "0x";
                        }
                        format!("{unsigned:x}")
                    }
                }
                'p' if is64 => format!("{arg:016X}"),
                'p' => format!("{:08X}", arg as u32),
                _ => bail!("unsupported wsprintf format"),
            };
            let minimum = if zero && !left {
                width
                    .saturating_sub(prefix.len())
                    .max(precision.unwrap_or(0))
            } else {
                precision.unwrap_or(0)
            };
            value.push_str(&"0".repeat(minimum.saturating_sub(digits.len())));
            value.push_str(&digits);
            count = prefix.len() + value.len();
        }
        let padding = " ".repeat(width.saturating_sub(count));
        if !left {
            result.push_str(&padding);
        }
        result.push_str(prefix);
        result.push_str(&value);
        if left {
            result.push_str(&padding);
        }
    }
    let bytes = encode(&result, wide);
    ensure!(bytes.len() + unit <= LIMIT, "wsprintf output too large");
    Ok(bytes)
}

pub(super) fn invoke(vm: &mut Vm, a: &[u64; 12], wide: bool) -> Result<u64> {
    let pattern = vm.string(a[1], wide)?;
    let mut out = format(&pattern, &a[2..], wide, vm.image.is64, |p, w| {
        vm.string(p, w)
    })?;
    let unit = if wide { 2 } else { 1 };
    let length = out.len() / unit;
    out.resize(out.len() + unit, 0);
    vm.write(a[0], &out)?;
    Ok(length as u64)
}
