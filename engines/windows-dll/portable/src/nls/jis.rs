//! ISO-2022-JP variants used by Windows. 50220 folds halfwidth kana to
//! fullwidth. 50221 designates Kana with ESC ( I. 50222 temporarily shifts
//! into Kana with SO/SI and resumes the previous ASCII or kanji mode.
use super::{encode_part, Failure, Result, INSUFFICIENT_BUFFER, LIMIT, NO_TRANSLATION};
use encoding_rs::{CoderResult, ISO_2022_JP};

pub(super) fn is_kana(c: &u16) -> bool {
    (0xff61..=0xff9f).contains(c)
}

pub(super) fn encode_kana(id: u32, mut input: &[u16], default: &[u8]) -> Result<(Vec<u8>, bool)> {
    let shifted = id == 50222;
    let mut encoder = ISO_2022_JP.new_encoder();
    let mut bytes = vec![0; (input.len() * 5 + 8).min(LIMIT)];
    let mut pos = 0;
    let mut replaced = false;
    let mut after_kana = false;
    loop {
        let end = input.iter().position(is_kana).unwrap_or(input.len());
        let last = end == input.len();
        let (n, used) = encode_part(
            &mut encoder,
            &input[..end],
            &mut bytes[pos..],
            default,
            !shifted || last,
        )?;
        replaced |= used;
        if !shifted && after_kana && (n == 0 || bytes[pos] != 0x1b) {
            if pos + n + 3 > bytes.len() {
                return Err(Failure::Win(INSUFFICIENT_BUFFER));
            }
            bytes.copy_within(pos..pos + n, pos + 3);
            bytes[pos..pos + 3].copy_from_slice(b"\x1b(B");
            pos += 3;
        }
        pos += n;
        if last {
            break;
        }
        if !shifted {
            // The upcoming ESC ( I supersedes a final ASCII reset.
            if bytes[..pos].ends_with(b"\x1b(B") {
                pos -= 3;
            }
            encoder = ISO_2022_JP.new_encoder();
        }
        input = &input[end..];
        let count = input.iter().take_while(|c| is_kana(c)).count();
        let prefix: &[u8] = if shifted { b"\x0e" } else { b"\x1b(I" };
        if pos + prefix.len() + count + usize::from(shifted) > bytes.len() {
            return Err(Failure::Win(INSUFFICIENT_BUFFER));
        }
        bytes[pos..pos + prefix.len()].copy_from_slice(prefix);
        pos += prefix.len();
        for ch in &input[..count] {
            bytes[pos] = (*ch - 0xff61) as u8 + 0x21;
            pos += 1;
        }
        if shifted {
            bytes[pos] = 0x0f;
            pos += 1;
        }
        input = &input[count..];
        after_kana = true;
    }
    bytes.truncate(pos);
    Ok((bytes, replaced))
}

pub(super) fn decode_shifted(mut input: &[u8], strict: bool) -> Result<Vec<u16>> {
    let mut decoder = ISO_2022_JP.new_decoder_without_bom_handling();
    let mut units = vec![0; (input.len() + 2).min(LIMIT / 2)];
    let mut pos = 0;
    loop {
        let end = input.iter().position(|&b| b == 0x0e).unwrap_or(input.len());
        let last = end == input.len();
        let (status, _, n, malformed) =
            decoder.decode_to_utf16(&input[..end], &mut units[pos..], last);
        if malformed && strict {
            return Err(Failure::Win(NO_TRANSLATION));
        }
        if status != CoderResult::InputEmpty {
            return Err(Failure::Win(INSUFFICIENT_BUFFER));
        }
        pos += n;
        if last {
            break;
        }
        input = &input[end + 1..];
        let count = input.iter().position(|&b| b == 0x0f).unwrap_or(input.len());
        if count == input.len() && strict {
            return Err(Failure::Win(NO_TRANSLATION));
        }
        if pos + count > units.len() {
            return Err(Failure::Win(INSUFFICIENT_BUFFER));
        }
        for &b in &input[..count] {
            units[pos] = match b {
                0x21..=0x5f => 0xff61 + u16::from(b - 0x21),
                0..=0x20 => u16::from(b),
                _ if strict => return Err(Failure::Win(NO_TRANSLATION)),
                _ => 0xfffd,
            };
            pos += 1;
        }
        input = &input[(count + 1).min(input.len())..];
    }
    units.truncate(pos);
    Ok(units)
}

#[cfg(test)]
mod tests {
    use super::super::{decode_page, encode_page};

    #[test]
    fn kana_modes_restore_ascii_or_kanji() {
        for (id, s, expected) in [
            (50221, "日ｶﾅ本", &b"\x1b$BF|\x1b(I6E\x1b$BK\\\x1b(B"[..]),
            (50222, "日ｶﾅ本", b"\x1b$BF|\x0e6E\x0fK\\\x1b(B"),
            (50221, "ｶﾅA", b"\x1b(I6E\x1b(BA"),
            (50222, "日ｶﾅ", b"\x1b$BF|\x0e6E\x0f\x1b(B"),
            (50222, "AｶBｶC\0", b"A\x0e6\x0fB\x0e6\x0fC\0"),
        ] {
            let units: Vec<_> = s.encode_utf16().collect();
            assert_eq!(
                encode_page(id, &units, b"?").unwrap(),
                (expected.to_vec(), false)
            );
            assert_eq!(decode_page(id, expected, true).unwrap(), units);
        }
        assert!(decode_page(50222, b"\x0e6E", true).is_err());
    }
}
