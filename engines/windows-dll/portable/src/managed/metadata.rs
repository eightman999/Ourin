//! Narrow ECMA-335 II.22-25 reader. No filesystem resolution or native loader.
use super::{program, Kind, Method, Op, Signature, Slot, Value, MAX_PACKET, MAX_STACK};
use anyhow::{bail, ensure, Context, Result};
use std::collections::HashMap;
use std::rc::Rc;

fn take(data: &[u8], pos: usize, count: usize) -> Result<&[u8]> {
    data.get(pos..pos.checked_add(count).context("CLI size overflow")?)
        .context("truncated CLI data")
}
fn short(data: &[u8], pos: usize) -> Result<usize> {
    Ok(u16::from_le_bytes(take(data, pos, 2)?.try_into()?) as usize)
}
pub(super) fn word(data: &[u8], pos: usize) -> Result<usize> {
    Ok(u32::from_le_bytes(take(data, pos, 4)?.try_into()?) as usize)
}
fn byte(data: &mut &[u8]) -> Result<u8> {
    let (&b, rest) = data.split_first().context("truncated CLI signature")?;
    *data = rest;
    Ok(b)
}
fn compressed(data: &mut &[u8]) -> Result<usize> {
    let n = byte(data)? as usize;
    match n {
        0..=127 => Ok(n),
        128..=191 => Ok((n & 63) << 8 | byte(data)? as usize),
        192..=223 => Ok((n & 31) << 24
            | (byte(data)? as usize) << 16
            | (byte(data)? as usize) << 8
            | byte(data)? as usize),
        _ => bail!("bad CLI compressed length"),
    }
}
fn blob(heap: &[u8], index: usize) -> Result<&[u8]> {
    let mut data = heap.get(index..).context("bad CLI blob index")?;
    let size = compressed(&mut data)?;
    take(data, 0, size)
}
fn name(data: &[u8]) -> Result<&str> {
    let n = data
        .iter()
        .take(256)
        .position(|&b| b == 0)
        .context("invalid CLI name")?;
    Ok(std::str::from_utf8(&data[..n])?)
}

// Map only file-backed bytes in a unique section, never a virtual address.
struct Pe<'a> {
    file: &'a [u8],
    sections: &'a [u8],
}
impl<'a> Pe<'a> {
    fn map(&self, addr: usize) -> Result<&'a [u8]> {
        let mut found = None;
        for row in self.sections.chunks_exact(40) {
            let rva = word(row, 12)?;
            let size = word(row, 16)?;
            if addr >= rva && addr - rva < size {
                ensure!(found.is_none(), "overlapping CLI sections");
                found = Some(&take(self.file, word(row, 20)?, size)?[addr - rva..]);
            }
        }
        found.context("bad CLI RVA")
    }
    fn read(file: &'a [u8]) -> Result<(Self, &'a [u8])> {
        ensure!(
            file.len() <= 32 * 1024 * 1024 && file.starts_with(b"MZ"),
            "bad managed image"
        );
        let p = word(file, 60)?;
        ensure!(
            take(file, p, 4)? == b"PE\0\0" && short(file, p + 22)? & 0x2000 != 0,
            "expected managed DLL"
        );
        let n = short(file, p + 6)?;
        ensure!((1..=96).contains(&n), "bad managed section count");
        let opt = take(file, p + 24, short(file, p + 20)?)?;
        let dirs = match (short(file, p + 4)?, short(opt, 0)?) {
            (0x14c, 0x10b) => 96,
            (0x8664, 0x20b) => 112,
            _ => bail!("unsupported managed platform"),
        };
        let pe = Self {
            file,
            sections: take(file, p + 24 + opt.len(), n * 40)?,
        };
        ensure!(
            word(opt, dirs - 4)? > 14 && word(opt, dirs + 14 * 8 + 4)? >= 72,
            "missing CLI header"
        );
        ensure!(
            take(opt, dirs + 9 * 8, 8)?.iter().all(|&b| b == 0)
                && take(opt, dirs + 13 * 8, 8)?.iter().all(|&b| b == 0),
            "native TLS or delayed imports on managed image"
        );
        let cli = take(pe.map(word(opt, dirs + 14 * 8)?)?, 0, 72)?;
        ensure!(
            word(cli, 0)? == 72 && word(cli, 16)? & 0x11 == 1 && cli[40..].iter().all(|&b| b == 0),
            "expected IL-only image"
        );
        let metadata = take(pe.map(word(cli, 8)?)?, 0, word(cli, 12)?)?;
        ensure!(metadata.starts_with(b"BSJB"), "missing CLI metadata");
        Ok((pe, metadata))
    }
}

// Row widths for the optimized stream with 2-byte heap, table and coded indices.
// The row bound keeps even 5-tag-bit HasCustomAttribute indices in two bytes.
const WIDTH: [usize; 45] = [
    10, 6, 14, 2, 6, 2, 14, 2, 6, 4, 6, 6, 6, 4, 6, 8, 6, 2, 4, 2, 6, 4, 2, 6, 6, 6, 2, 2, 8, 6, 8,
    4, 22, 4, 12, 20, 6, 14, 8, 14, 12, 4, 8, 4, 4,
];
struct Tables<'a> {
    rows: [&'a [u8]; 45],
    names: &'a [u8],
    blobs: &'a [u8],
    strings: &'a [u8],
}
impl<'a> Tables<'a> {
    fn parse(md: &'a [u8]) -> Result<Self> {
        let mut at = 16 + ((word(md, 12)? + 3) & !3);
        let count = short(md, at + 2)?;
        ensure!(count <= 16, "too many CLI streams");
        at += 4;
        let mut streams = HashMap::new();
        for _ in 0..count {
            let data = take(md, word(md, at)?, word(md, at + 4)?)?;
            let key = name(md.get(at + 8..).context("missing CLI stream name")?)?;
            ensure!(streams.insert(key, data).is_none(), "duplicate CLI stream");
            at += 8 + ((key.len() + 4) & !3);
        }
        let tables = *streams.get("#~").context("expected optimized CLI tables")?;
        ensure!(take(tables, 6, 1)? == [0], "wide CLI indices not supported");
        let valid = u64::from_le_bytes(take(tables, 8, 8)?.try_into()?);
        ensure!(valid >> 45 == 0, "unsupported CLI tables");
        let mut offset = 24 + valid.count_ones() as usize * 4;
        let mut next = 24;
        let mut rows = [&md[..0]; 45];
        for (i, &width) in WIDTH.iter().enumerate() {
            if valid & (1 << i) == 0 {
                continue;
            }
            let n = word(tables, next)?;
            ensure!(n < 2048, "CLI table limit");
            next += 4;
            rows[i] = take(tables, offset, width * n)?;
            offset += width * n;
        }
        ensure!(
            rows[0].len() == WIDTH[0]
                && rows[32].len() == WIDTH[32]
                && rows[28].is_empty()
                && rows[4].len() <= 128 * WIDTH[4],
            "invalid CLI assembly or external interop"
        );
        Ok(Self {
            rows,
            names: streams.get("#Strings").context("missing CLI names")?,
            blobs: streams.get("#Blob").context("missing CLI blobs")?,
            strings: streams.get("#US").copied().unwrap_or_default(),
        })
    }
    fn row(&self, id: usize, index: usize) -> Result<&'a [u8]> {
        ensure!(index > 0, "null CLI token");
        take(self.rows[id], (index - 1) * WIDTH[id], WIDTH[id])
    }
    fn text(&self, row: &[u8], offset: usize) -> Result<&'a str> {
        name(
            self.names
                .get(short(row, offset)?..)
                .context("bad CLI identifier")?,
        )
    }
    fn type_name(&self, idx: usize) -> Result<String> {
        let row = self.row(1, idx)?;
        Ok(format!("{}.{}", self.text(row, 4)?, self.text(row, 2)?))
    }

    // ECMA-335 II.22.2 (Assembly) and II.22.5 (AssemblyRef). Library
    // bindings are limited to unsigned, culture-neutral assemblies. Normal
    // framework references continue to use the closed set of intrinsics.
    fn identity(&self, row: &[u8], reference: bool) -> Result<Option<Identity>> {
        let at = if reference { 0 } else { 4 };
        if word(row, at + 8)? != 0
            || short(row, at + 12)? != 0
            || short(row, at + 16)? != 0
            || (reference && short(row, 18)? != 0)
        {
            return Ok(None);
        }
        let name = self.text(row, at + 14)?.to_ascii_lowercase();
        Ok(Some(Identity {
            name,
            version: take(row, at, 8)?.try_into()?,
        }))
    }

    fn reference(&self, idx: usize) -> Result<Option<Identity>> {
        let ty = self.row(1, idx)?;
        let scope = short(ty, 0)?;
        if scope & 3 != 2 || self.text(ty, 2)?.contains('.') {
            return Ok(None);
        }
        self.identity(self.row(35, scope >> 2)?, true)
    }
    fn kind(&self, sig: &mut &[u8]) -> Result<Kind> {
        Ok(match byte(sig)? {
            1 => Kind::Void,
            2 => Kind::Bool,
            3 => Kind::Char,
            8 => Kind::Int,
            0x0e => Kind::Text,
            0x10 if byte(sig)? == 8 => Kind::RefInt,
            0x11 => {
                // Only the known numeric dialog enums. Keep distinct signature types.
                // No assembly resolution or arbitrary struct layout.
                let token = compressed(sig)?;
                ensure!(token & 3 == 1, "unsupported CLI value type");
                match self.type_name(token >> 2)?.as_str() {
                    "System.Windows.MessageBoxResult" => Kind::WpfResult,
                    "System.Windows.MessageBoxButton" => Kind::WpfButton,
                    "System.Windows.MessageBoxImage" => Kind::WpfImage,
                    "Microsoft.VisualBasic.MsgBoxResult" => Kind::VbResult,
                    "Microsoft.VisualBasic.MsgBoxStyle" => Kind::VbStyle,
                    "System.Windows.Forms.DialogResult" => Kind::DialogResult,
                    "System.Windows.Forms.MessageBoxButtons" => Kind::DialogButtons,
                    "System.Windows.Forms.MessageBoxIcon" => Kind::DialogIcon,
                    "System.Windows.Forms.MessageBoxDefaultButton" => Kind::DefaultButton,
                    _ => bail!("unsupported CLI value type"),
                }
            }
            0x18 => Kind::Ptr,
            0x1c => Kind::Object,
            0x1d if byte(sig)? == 5 => Kind::Bytes,
            0x12 => {
                let token = compressed(sig)?;
                ensure!(token & 3 == 1, "unsupported CLI reference type");
                match self.type_name(token >> 2)?.as_str() {
                    "System.Text.Encoding" => Kind::Encoding,
                    "System.Text.StringBuilder" => Kind::Builder,
                    _ => bail!("unsupported CLI reference type"),
                }
            }
            _ => bail!("unsupported CLI type"),
        })
    }
    fn signature(&self, idx: usize) -> Result<Signature> {
        let mut sig = blob(self.blobs, idx)?;
        let convention = byte(&mut sig)?;
        ensure!(matches!(convention, 0 | 32), "unsupported CLI convention");
        let n = compressed(&mut sig)?;
        ensure!(n <= 16, "CLI argument limit");
        let ret = self.kind(&mut sig)?;
        let args = (0..n)
            .map(|_| self.kind(&mut sig))
            .collect::<Result<Vec<_>>>()?;
        ensure!(
            sig.is_empty() && !args.contains(&Kind::Void),
            "invalid CLI signature"
        );
        Ok(Signature {
            instance: convention == 32,
            ret,
            args,
        })
    }
    fn body(&self, raw: &[u8], total: &mut usize) -> Result<(Vec<Op>, Vec<Slot>, usize)> {
        let flags = short(raw, 0)?;
        let (header, len, locals, max_stack) = match flags & 3 {
            2 => (1, (raw[0] >> 2) as usize, 0, 8),
            3 if flags & !0x10 == 0x3003 && short(raw, 2)? <= MAX_STACK => {
                (12, word(raw, 4)?, word(raw, 8)?, short(raw, 2)?)
            }
            _ => bail!("unsupported CLI method header or exception handlers"),
        };
        *total += len;
        ensure!(*total <= 256 * 1024, "CLI method budget");
        let mut values = Vec::new();
        if locals != 0 {
            ensure!(locals >> 24 == 17, "invalid CLI locals");
            let mut sig = blob(self.blobs, short(self.row(17, locals & 0xffffff)?, 0)?)?;
            ensure!(byte(&mut sig)? == 7, "invalid CLI local signature");
            let count = compressed(&mut sig)?;
            ensure!(count <= 64, "CLI locals limit");
            for _ in 0..count {
                values.push(self.kind(&mut sig)?.initial()?);
            }
            ensure!(sig.is_empty(), "bad CLI locals");
        }
        Ok((program(take(raw, header, len)?)?, values, max_stack))
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct Identity {
    pub name: String,
    version: [u8; 8],
}

pub(super) struct External {
    pub owner: String,
    pub name: String,
    pub sig: Option<Signature>,
    pub assembly: Option<Identity>,
    pub target: Option<(usize, usize)>,
}
pub(super) struct Image {
    pub machine: usize,
    pub identity: Option<Identity>,
    pub public_types: HashMap<usize, String>,
    pub libraries: Vec<Image>,
    pub methods: Vec<Option<Method>>,
    pub types: Vec<String>,
    pub external: Vec<Option<External>>,
    pub initial: Vec<Option<Slot>>,
    pub strings: Vec<u8>,
}
impl Image {
    pub fn parse(data: &[u8]) -> Result<Self> {
        let (pe, md) = Pe::read(data)?;
        let t = Tables::parse(md)?;
        let mut initial = Vec::new();
        for field in t.rows[4].chunks_exact(WIDTH[4]) {
            if short(field, 0)? & 0x10 == 0 {
                initial.push(None);
                continue;
            }
            let mut sig = blob(t.blobs, short(field, 4)?)?;
            ensure!(byte(&mut sig)? == 6, "bad static CLI field");
            let value = t.kind(&mut sig)?.initial()?;
            ensure!(sig.is_empty(), "invalid CLI field");
            initial.push(Some(value));
        }
        let mut methods = Vec::new();
        let mut total = 0;
        let mut owners = Vec::new();
        let mut public_types = HashMap::new();
        for ty in t.rows[2].chunks_exact(WIDTH[2]) {
            let first = short(ty, 12)?;
            ensure!(
                first > 0
                    && first <= t.rows[6].len() / WIDTH[6] + 1
                    && first >= owners.last().copied().unwrap_or(1),
                "bad CLI method list"
            );
            owners.push(first);
            if word(ty, 0)? & 7 == 1 {
                let class = t.text(ty, 4)?;
                if !class.is_empty() && !class.contains('.') {
                    public_types.insert(owners.len(), format!("{}.{}", t.text(ty, 6)?, class));
                }
            }
        }
        for (i, row) in t.rows[6].chunks_exact(WIDTH[6]).enumerate() {
            let flags = short(row, 6)?;
            ensure!(flags & 0x2000 == 0, "CLI P/Invoke refused");
            if flags & 16 == 0 {
                methods.push(None);
                continue;
            }
            let owner = owners.partition_point(|&first| first <= i + 1);
            ensure!(
                owner > 1 && short(row, 4)? & 0x1017 == 0,
                "unsupported CLI method implementation"
            );
            let sig = t.signature(short(row, 10)?)?;
            ensure!(!sig.instance, "invalid static signature");
            let (code, locals, max_stack) = t.body(pe.map(word(row, 0)?)?, &mut total)?;
            methods.push(Some(Method {
                public: flags & 7 == 6,
                owner,
                name: t.text(row, 8)?.to_owned(),
                sig,
                code,
                locals,
                max_stack,
            }));
        }
        let mut external = Vec::new();
        for row in t.rows[10].chunks_exact(WIDTH[10]) {
            let parent = short(row, 0)?;
            if parent & 7 != 1 {
                external.push(None);
                continue;
            }
            let index = short(row, 4)?;
            let sig = match blob(t.blobs, index)? {
                [6, 0x18] | [6, 0x0e] => None,
                _ => match t.signature(index) {
                    Ok(method) => Some(method),
                    Err(_) => {
                        external.push(None);
                        continue;
                    }
                },
            };
            external.push(Some(External {
                owner: t.type_name(parent >> 3)?,
                name: t.text(row, 2)?.to_owned(),
                sig,
                assembly: t.reference(parent >> 3)?,
                target: None,
            }));
        }
        let types = (1..=t.rows[1].len() / WIDTH[1])
            .map(|idx| t.type_name(idx))
            .collect::<Result<_>>()?;
        Ok(Self {
            machine: short(data, word(data, 60)? + 4)?,
            identity: t.identity(t.row(32, 1)?, false)?,
            public_types,
            libraries: Vec::new(),
            methods,
            external,
            types,
            initial,
            strings: t.strings.to_vec(),
        })
    }
    pub fn literal(&self, token: usize, remaining: &mut usize) -> Result<Value> {
        ensure!(token >> 24 == 0x70, "invalid CLI string token");
        let raw = blob(&self.strings, token & 0xffffff)?;
        ensure!(
            raw.len() % 2 == 1 && raw.len() <= *remaining / 2 && raw.len() <= 2 * MAX_PACKET + 1,
            "CLI string limit"
        );
        *remaining -= raw.len() * 2;
        let chars = raw
            .chunks_exact(2)
            .map(|v| u16::from_le_bytes([v[0], v[1]]));
        let text = char::decode_utf16(chars).collect::<Result<String, _>>()?;
        ensure!(text.len() <= MAX_PACKET, "CLI literal limit");
        Ok(Value::Text(Rc::from(text)))
    }
}
