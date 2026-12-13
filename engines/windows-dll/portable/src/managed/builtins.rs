//! Exact managed operations, implemented on bounded guest values only.
//! Names in metadata are never used for dynamic dispatch to host libraries.
use super::{metadata::External, Frame, Kind, Signature, Value, MAX_PACKET};
use crate::nls::{explicit_page, managed_bytes, managed_text};
use anyhow::{bail, ensure, Context, Result};
use encoding_rs::SHIFT_JIS;
use std::{cell::RefCell, rc::Rc};
use Value::*;

fn text(s: &str) -> Result<Value> {
    ensure!(s.len() <= MAX_PACKET, "CLI string too large");
    Ok(Text(Rc::from(s)))
}
fn range(start: i32, len: i32, size: usize) -> Result<std::ops::Range<usize>> {
    ensure!(
        start >= 0 && len >= 0 && start as usize + len as usize <= size,
        "invalid CLI buffer range"
    );
    Ok(start as usize..start as usize + len as usize)
}
fn decode(id: u32, bytes: &[u8]) -> Result<Value> {
    text(&managed_text(id, bytes).context("invalid CLI encoded string")?)
}

fn named_encoding(name: &str) -> Result<u32> {
    ensure!(name.len() <= 32, "unsupported CLI encoding");
    let id = match name.to_ascii_lowercase().as_str() {
        "utf-8" | "utf8" => 65001,
        "shift_jis" | "shift-jis" | "sjis" | "windows-31j" | "cp932" => 932,
        "gbk" | "gb2312" | "cp936" => 936,
        "euc-kr" | "ks_c_5601-1987" | "cp949" => 949,
        "big5" | "cp950" => 950,
        "windows-1252" | "cp1252" => 1252,
        "euc-jp" | "euc_jp" => 51932,
        "iso-2022-jp" => 50220,
        _ => bail!("unsupported CLI encoding"),
    };
    Ok(id)
}

impl Frame<'_> {
    fn message_box(&mut self, method: &External, args: &[Value]) -> Result<Value> {
        let sig = method.sig.as_ref().context("missing dialog signature")?;
        let wpf = method.owner == "System.Windows.MessageBox";
        let (result, supported) = if wpf {
            (
                Kind::WpfResult,
                [
                    Kind::Text,
                    Kind::Text,
                    Kind::WpfButton,
                    Kind::WpfImage,
                    Kind::WpfResult,
                ],
            )
        } else {
            (
                Kind::DialogResult,
                [
                    Kind::Text,
                    Kind::Text,
                    Kind::DialogButtons,
                    Kind::DialogIcon,
                    Kind::DefaultButton,
                ],
            )
        };
        ensure!(
            !sig.instance
                && sig.ret == result
                && !args.is_empty()
                && supported.starts_with(&sig.args)
                && args.len() == sig.args.len(),
            "unsupported managed dialog overload"
        );
        let string = |i| match args.get(i) {
            None | Some(Null) => Ok(""),
            Some(value) => value.text(),
        };
        let flags = |i| {
            args.get(i)
                .map(Value::num)
                .transpose()
                .map(|v| v.unwrap_or(0))
        };
        let buttons = flags(2)?;
        let icon = flags(3)?;
        // WPF supplies a result ID, while the wire format encodes a button position.
        let default = if wpf {
            match (buttons, flags(4)?) {
                (0 | 1 | 3 | 4, 0) | (0 | 1, 1) | (3 | 4, 6) => 0,
                (1, 2) | (3 | 4, 7) => 256,
                (3, 2) => 512,
                _ => bail!("invalid managed dialog flags"),
            }
        } else {
            flags(4)?
        };
        ensure!(
            matches!(buttons, 0..=6)
                && matches!(icon, 0 | 16 | 32 | 48 | 64)
                && matches!(default, 0 | 256 | 512 | 768),
            "invalid managed dialog flags"
        );
        let style = (buttons | icon | default) as u32;
        Ok(Num(self.gui.managed_prompt(
            style,
            string(1)?,
            string(0)?,
        )?))
    }

    fn vb_message_box(&mut self, method: &External, args: &[Value]) -> Result<Value> {
        // VB's optional arguments are materialized by the compiler. Do not
        // invoke ToString on arbitrary objects or infer a host application name.
        let sig = method.sig.as_ref().context("missing dialog signature")?;
        ensure!(
            !sig.instance
                && sig.ret == Kind::VbResult
                && sig.args == [Kind::Object, Kind::VbStyle, Kind::Object],
            "unsupported managed dialog overload"
        );
        let [Text(prompt), Num(style), title] = args else {
            bail!("invalid managed dialog text");
        };
        let caption = match title {
            Null => "",
            Text(s) => s.as_ref(),
            _ => bail!("invalid managed dialog text"),
        };
        let style = *style as u32;
        let count = match style & 15 {
            0 => 1,
            1 | 4 | 5 => 2,
            2 | 3 => 3,
            _ => bail!("invalid managed dialog flags"),
        };
        ensure!(
            style & !0x37f == 0
                && matches!(style & 0x70, 0 | 16 | 32 | 48 | 64)
                && (style >> 8) < count,
            "invalid managed dialog flags"
        );
        Ok(Num(self.gui.managed_prompt(style, caption, prompt)?))
    }

    pub(super) fn string_builder(
        &mut self,
        ctor: &External,
        sig: &Signature,
        args: &[Value],
    ) -> Result<Value> {
        ensure!(
            ctor.owner == "System.Text.StringBuilder"
                && ctor.name == ".ctor"
                && sig.instance
                && sig.ret == Kind::Void,
            "unsupported CLI constructor"
        );
        let (initial, capacity): (&str, i32) = match (sig.args.as_slice(), args) {
            ([], []) | ([Kind::Text], [Null]) => ("", 0),
            ([Kind::Int], [Num(size)]) | ([Kind::Text, Kind::Int], [Null, Num(size)]) => {
                ("", *size)
            }
            ([Kind::Text], [Text(s)]) => (s, 0),
            ([Kind::Text, Kind::Int], [Text(s), Num(size)]) => (s, *size),
            _ => bail!("unsupported CLI constructor"),
        };
        // Capacity is a hint. Never reserve based on a guest-provided size.
        ensure!(
            (0..=MAX_PACKET as i32).contains(&capacity) && initial.len() <= MAX_PACKET,
            "CLI builder limit"
        );
        self.charge(initial.len() + 32)?;
        Ok(Builder(Rc::new(RefCell::new(initial.to_owned()))))
    }

    fn builder_method(
        &mut self,
        member: &External,
        builder: &Rc<RefCell<String>>,
        args: &[Value],
    ) -> Result<Value> {
        let sig = member
            .sig
            .as_ref()
            .context("unsupported CLI member signature")?;
        ensure!(sig.instance, "bad CLI builder method");
        let mut output = builder.borrow_mut();
        let converted;
        let value: &str = match (member.name.as_str(), sig.args.as_slice(), args) {
            ("ToString", [], []) => {
                self.charge(output.len())?;
                return text(&output);
            }
            ("get_Length", [], []) => {
                self.charge(output.len())?;
                return Ok(Num(output.encode_utf16().count() as i32));
            }
            ("Clear", [], []) => {
                output.clear();
                ""
            }
            ("AppendLine", [], []) | ("Append" | "AppendLine", [Kind::Text], [Null]) => "",
            ("Append" | "AppendLine", [Kind::Text], [Text(s)]) => s,
            ("Append", [Kind::Bool], [Num(0)]) => "False",
            ("Append", [Kind::Bool], [Num(_)]) => "True",
            ("Append", [Kind::Int], [Num(n)]) => {
                converted = n.to_string();
                &converted
            }
            ("Append", [Kind::Char], [Num(n)]) => {
                let ch = char::from_u32((*n as u16) as u32).context("unsupported CLI character")?;
                converted = ch.to_string();
                &converted
            }
            _ => bail!("unsupported CLI builder method"),
        };
        // Windows line endings are part of SHIORI, PLUGIN and SAORI packets.
        let end = if member.name == "AppendLine" {
            "\r\n"
        } else {
            ""
        };
        let added = value.len() + end.len();
        ensure!(output.len() + added <= MAX_PACKET, "CLI builder limit");
        self.charge(added)?;
        output.push_str(value);
        output.push_str(end);
        Ok(Builder(Rc::clone(builder)))
    }

    pub(super) fn allocate(&mut self, bytes: Vec<u8>) -> Result<Value> {
        ensure!(
            bytes.len() <= MAX_PACKET + 1 && self.handles.len() < 1024,
            "CLI allocation limit"
        );
        self.charge(bytes.len())?;
        self.handles.push(Some(bytes));
        Ok(Ptr(self.handles.len() - 1))
    }
    pub(super) fn memory(&self, id: usize) -> Result<&[u8]> {
        self.handles
            .get(id)
            .and_then(Option::as_deref)
            .context("invalid CLI handle")
    }
    pub(super) fn builtin(&mut self, m: &External, a: &[Value]) -> Result<Option<Value>> {
        let name = m.name.as_str();
        for v in a {
            let len = match v {
                Text(s) => s.len(),
                Bytes(b) => b.borrow().len(),
                Ptr(p) if *p != 0 => self.memory(*p)?.len(),
                _ => 0,
            };
            self.charge(len + 1)?;
        }
        let result = match (m.owner.as_str(), name, a) {
            ("System.Windows.Forms.MessageBox" | "System.Windows.MessageBox", "Show", _) => {
                self.message_box(m, a)?
            }
            ("Microsoft.VisualBasic.Interaction", "MsgBox", _) => self.vb_message_box(m, a)?,
            ("System.Text.StringBuilder", _, [Builder(builder), rest @ ..]) => {
                self.builder_method(m, builder, rest)?
            }
            ("System.Object", "ToString", [Builder(builder)]) => {
                self.builder_method(m, builder, &[])?
            }
            ("System.String", "Concat", args) if (1..=4).contains(&args.len()) => {
                let mut out = String::new();
                for v in args {
                    match v {
                        Text(s) => out.push_str(s),
                        Null => {}
                        Num(n) => out.push_str(&n.to_string()),
                        _ => bail!("unsupported CLI concatenation"),
                    }
                }
                text(&out)?
            }
            ("System.String", "Equals" | "op_Equality" | "op_Inequality", [x, y]) => {
                let equal = match (x, y) {
                    (Null, Null) => true,
                    (Null, _) | (_, Null) => false,
                    _ => x.text()? == y.text()?,
                };
                Num((equal ^ (name == "op_Inequality")) as i32)
            }
            ("System.String", "IsNullOrEmpty", [x]) => {
                Num((matches!(x, Null) || x.text()?.is_empty()) as i32)
            }
            (
                "System.String",
                "Contains" | "StartsWith" | "EndsWith" | "IndexOf",
                [Text(s), Text(needle)],
            ) => Num(match name {
                "Contains" => s.contains(needle.as_ref()) as i32,
                "StartsWith" => s.starts_with(needle.as_ref()) as i32,
                "EndsWith" => s.ends_with(needle.as_ref()) as i32,
                _ => s
                    .find(needle.as_ref())
                    .map_or(-1, |i| s[..i].encode_utf16().count() as i32),
            }),
            ("System.String", "Replace", [Text(s), Text(old), Text(new)]) => {
                ensure!(!old.is_empty(), "invalid CLI replace");
                let count = s.matches(old.as_ref()).count();
                let len = s.len() - old.len() * count + new.len() * count;
                ensure!(len <= MAX_PACKET, "CLI replacement limit");
                self.charge(len)?;
                text(&s.replace(old.as_ref(), new))?
            }
            ("System.String", "get_Length", [Text(s)]) => Num(s.encode_utf16().count() as i32),
            ("System.String", "get_Chars", [Text(s), Num(i)]) => Num(s
                .encode_utf16()
                .nth(*i as usize)
                .context("bad CLI character index")?
                as i32),
            (
                "System.String",
                "Substring",
                [Text(s), Num(start)] | [Text(s), Num(start), Num(_)],
            ) => {
                let units: Vec<_> = s.encode_utf16().collect();
                let len = if a.len() == 3 {
                    a[2].num()?
                } else {
                    (units.len() as i32)
                        .checked_sub(*start)
                        .context("bad substring")?
                };
                text(&String::from_utf16(
                    &units[range(*start, len, units.len())?],
                )?)?
            }
            ("System.String", "Trim", [Text(s)]) => text(s.trim())?,
            ("System.Int32" | "System.Object", "ToString", [Num(n)]) => text(&n.to_string())?,
            ("System.Text.Encoding", "get_UTF8", []) => Value::Encoding(65001),
            ("System.Text.Encoding", "GetEncoding", [Num(id)]) => {
                explicit_page(*id as u32).context("unsupported CLI encoding")?;
                Value::Encoding(*id as u32)
            }
            ("System.Text.Encoding", "GetEncoding", [Text(name)]) => {
                Value::Encoding(named_encoding(name)?)
            }
            ("System.Text.Encoding", "GetString", [Value::Encoding(e), Bytes(b)]) => {
                decode(*e, &b.borrow())?
            }
            (
                "System.Text.Encoding",
                "GetString",
                [Value::Encoding(e), Bytes(b), Num(i), Num(n)],
            ) => {
                let data = b.borrow();
                decode(*e, &data[range(*i, *n, data.len())?])?
            }
            (
                "System.Text.Encoding",
                "GetBytes" | "GetByteCount",
                [Value::Encoding(e), Text(s)],
            ) => {
                let data = managed_bytes(*e, s).context("invalid CLI encoded data")?;
                ensure!(data.len() <= MAX_PACKET, "invalid CLI encoded data");
                if name == "GetByteCount" {
                    Num(data.len() as i32)
                } else {
                    Value::bytes(data)
                }
            }
            ("System.IntPtr", "op_Equality" | "op_Inequality", [Ptr(x), Ptr(y)]) => {
                Num(((x == y) ^ (name == "op_Inequality")) as i32)
            }
            (
                "System.IntPtr",
                "op_Equality" | "op_Inequality",
                [LengthPtr, LengthPtr | Ptr(_)] | [Ptr(_), LengthPtr],
            ) => Num((matches!(a, [LengthPtr, LengthPtr]) ^ (name == "op_Inequality")) as i32),
            ("System.Runtime.InteropServices.Marshal", "ReadInt32", [LengthPtr]) => {
                ensure!(
                    m.sig.as_ref().is_some_and(|sig| !sig.instance
                        && sig.ret == Kind::Int
                        && sig.args == [Kind::Ptr]),
                    "invalid CLI length read signature"
                );
                Num(self.length)
            }
            ("System.Runtime.InteropServices.Marshal", "WriteInt32", [LengthPtr, Num(len)]) => {
                ensure!(
                    m.sig.as_ref().is_some_and(|sig| !sig.instance
                        && sig.ret == Kind::Void
                        && sig.args == [Kind::Ptr, Kind::Int]),
                    "invalid CLI length write signature"
                );
                ensure!(
                    (0..=MAX_PACKET as i32).contains(len),
                    "invalid CLI reply length"
                );
                self.length = *len;
                return Ok(None);
            }
            ("System.Runtime.InteropServices.Marshal", "AllocHGlobal", [Num(size)]) => {
                ensure!(
                    (0..=MAX_PACKET as i32).contains(size),
                    "invalid CLI allocation"
                );
                self.allocate(vec![0; *size as usize])?
            }
            ("System.Runtime.InteropServices.Marshal", "FreeHGlobal", [Ptr(p)]) => {
                if *p != 0 {
                    self.handles[*p] = None;
                }
                return Ok(None);
            }
            (
                "System.Runtime.InteropServices.Marshal",
                "Copy",
                [Ptr(p), Bytes(b), Num(i), Num(n)],
            ) => {
                let mut dest = b.borrow_mut();
                let span = range(*i, *n, dest.len())?;
                dest[span].copy_from_slice(
                    self.memory(*p)?
                        .get(..*n as usize)
                        .context("CLI read bounds")?,
                );
                return Ok(None);
            }
            (
                "System.Runtime.InteropServices.Marshal",
                "Copy",
                [Bytes(b), Num(i), Ptr(p), Num(n)],
            ) => {
                let src = b.borrow();
                let span = range(*i, *n, src.len())?;
                self.handles
                    .get_mut(*p)
                    .and_then(Option::as_deref_mut)
                    .and_then(|v| v.get_mut(..span.len()))
                    .context("CLI write bounds")?
                    .copy_from_slice(&src[span]);
                return Ok(None);
            }
            (
                "System.Runtime.InteropServices.Marshal",
                "PtrToStringUTF8" | "PtrToStringAnsi",
                [Ptr(p)] | [Ptr(p), Num(_)],
            ) => {
                let bytes = self.memory(*p)?;
                let len = if a.len() == 2 {
                    a[1].num()? as usize
                } else {
                    bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len())
                };
                decode(
                    if name.ends_with("Ansi") { 932 } else { 65001 },
                    bytes.get(..len).context("CLI text bounds")?,
                )?
            }
            ("System.Runtime.InteropServices.Marshal", "StringToHGlobalAnsi", [Text(s)]) => {
                let (data, _, error) = SHIFT_JIS.encode(s);
                ensure!(!error, "invalid CLI ANSI string");
                let mut bytes = data.into_owned();
                bytes.push(0);
                self.allocate(bytes)?
            }
            _ => bail!("unsupported managed library call"),
        };
        Ok(Some(result))
    }
}
