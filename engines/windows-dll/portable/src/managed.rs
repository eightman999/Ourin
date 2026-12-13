//! Restricted, interpreted CIL guest. Values never contain host addresses. There
//! is no CLR/JIT, native ABI dispatch, reflection or filesystem lookup.
mod builtins;
mod libraries;
mod metadata;
use anyhow::{bail, ensure, Context, Result};
use metadata::Image;
use std::{cell::RefCell, rc::Rc};

const MAX_PACKET: usize = 1024 * 1024;
const MAX_STACK: usize = 128;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Void,
    Bool,
    Char,
    Int,
    Text,
    Bytes,
    Encoding,
    Builder,
    DialogResult,
    DialogButtons,
    DialogIcon,
    DefaultButton,
    WpfResult,
    WpfButton,
    WpfImage,
    VbResult,
    VbStyle,
    Ptr,
    RefInt,
    Object,
}
#[derive(Clone)]
enum Value {
    Null,
    Num(i32),
    Text(Rc<str>),
    Bytes(Rc<RefCell<Vec<u8>>>),
    Builder(Rc<RefCell<String>>),
    Encoding(u32),
    Ptr(usize),
    // A distinct per-frame capability: never a guest allocation or a host address.
    LengthPtr,
    RefInt,
}
#[derive(Clone)]
struct Slot {
    kind: Kind,
    value: Value,
}
impl Kind {
    fn initial(self) -> Result<Slot> {
        let value = match self {
            Self::Int
            | Self::Bool
            | Self::Char
            | Self::DialogResult
            | Self::DialogButtons
            | Self::DialogIcon
            | Self::DefaultButton
            | Self::WpfResult
            | Self::WpfButton
            | Self::WpfImage
            | Self::VbResult
            | Self::VbStyle => Value::Num(0),
            Self::Ptr => Value::Ptr(0),
            Self::Text | Self::Bytes | Self::Encoding | Self::Builder | Self::Object => Value::Null,
            _ => bail!("unsupported CLI storage"),
        };
        Ok(Slot { kind: self, value })
    }
    fn accepts(self, v: &Value) -> bool {
        match self {
            Self::Bool
            | Self::Char
            | Self::Int
            | Self::DialogResult
            | Self::DialogButtons
            | Self::DialogIcon
            | Self::DefaultButton
            | Self::WpfResult
            | Self::WpfButton
            | Self::WpfImage
            | Self::VbResult
            | Self::VbStyle => matches!(v, Value::Num(_)),
            Self::Bytes => matches!(v, Value::Null | Value::Bytes(_)),
            Self::Text => matches!(v, Value::Null | Value::Text(_)),
            Self::Ptr => matches!(v, Value::Ptr(_) | Value::LengthPtr),
            Self::Encoding => matches!(v, Value::Null | Value::Encoding(_)),
            Self::Builder => matches!(v, Value::Null | Value::Builder(_)),
            Self::Object => !matches!(v, Value::RefInt | Value::LengthPtr),
            Self::RefInt => matches!(v, Value::RefInt),
            Self::Void => false,
        }
    }
}
impl Value {
    fn num(&self) -> Result<i32> {
        if let Self::Num(n) = self {
            Ok(*n)
        } else {
            bail!("expected CLI integer")
        }
    }
    fn text(&self) -> Result<&str> {
        if let Self::Text(s) = self {
            Ok(s)
        } else {
            bail!("expected CLI string")
        }
    }
    fn bytes(data: Vec<u8>) -> Self {
        Self::Bytes(Rc::new(RefCell::new(data)))
    }
    fn array(&self) -> Result<&RefCell<Vec<u8>>> {
        if let Self::Bytes(b) = self {
            Ok(b)
        } else {
            bail!("expected CLI byte array")
        }
    }
    fn truth(&self) -> bool {
        !matches!(self, Self::Null | Self::Ptr(0) | Self::Num(0))
    }
}
#[derive(PartialEq, Eq)]
struct Signature {
    instance: bool,
    args: Vec<Kind>,
    ret: Kind,
}
impl Signature {
    fn validate(&self, args: &[Value]) -> Result<()> {
        let start = self.instance as usize;
        ensure!(
            args.len() == self.args.len() + start
                && self
                    .args
                    .iter()
                    .zip(&args[start..])
                    .all(|(k, v)| k.accepts(v)),
            "invalid CLI arguments"
        );
        Ok(())
    }
}
#[derive(Clone, Copy)]
struct Op {
    code: u16,
    operand: i32,
}
struct Method {
    owner: usize,
    public: bool,
    name: String,
    sig: Signature,
    code: Vec<Op>,
    locals: Vec<Slot>,
    max_stack: usize,
}

// Decode first. A branch may target only the first byte of a known instruction.
fn program(raw: &[u8]) -> Result<Vec<Op>> {
    let mut offsets = Vec::new();
    let mut code = Vec::new();
    let mut at = 0;
    while at < raw.len() {
        offsets.push(at);
        let mut op = raw[at] as u16;
        at += 1;
        if op == 0xfe {
            op = 0x100 + *raw.get(at).context("bad CLI opcode")? as u16;
            at += 1;
        }
        let mut n = match op {
            0x0e | 0x11..=0x13 => *raw.get(at).context("bad CLI slot")? as i32,
            0x1f | 0x2b..=0x37 => *raw.get(at).context("bad CLI branch")? as i8 as i32,
            0x20 | 0x28 | 0x38..=0x44 | 0x6f | 0x72 | 0x73 | 0x7e..=0x80 | 0x8c | 0x8d | 0x116 => {
                let x = metadata::word(raw, at)?;
                at += 3;
                x as i32
            }
            0
            | 2..=0x0d
            | 0x14..=0x1e
            | 0x25
            | 0x26
            | 0x2a
            | 0x4a
            | 0x54
            | 0x58..=0x66
            | 0x69
            | 0x6d
            | 0x8e
            | 0x90
            | 0x91
            | 0x9c
            | 0xd1..=0xd3
            | 0xe0
            | 0x101..=0x105 => {
                code.push(Op {
                    code: op,
                    operand: 0,
                });
                continue;
            }
            _ => bail!("unsupported CLI opcode"),
        };
        at += 1;
        if (0x2b..=0x44).contains(&op) {
            let target = at as i64 + n as i64;
            ensure!(
                (0..raw.len() as i64).contains(&target),
                "CLI branch outside method"
            );
            n = target as i32;
        }
        code.push(Op {
            code: op,
            operand: n,
        });
    }
    for op in &mut code {
        if (0x2b..=0x44).contains(&op.code) {
            op.operand = offsets
                .binary_search(&(op.operand as usize))
                .ok()
                .context("misaligned CLI branch")? as i32;
        }
    }
    Ok(code)
}

fn token<T>(table: &[Option<T>], n: usize, id: usize) -> Result<&T> {
    ensure!(n >> 24 == id && n & 0xffffff != 0, "invalid CLI token");
    table
        .get((n & 0xffffff) - 1)
        .and_then(Option::as_ref)
        .context("missing CLI token")
}
fn pop(stack: &mut Vec<Value>) -> Result<Value> {
    stack.pop().context("empty CLI stack")
}

// Budget applies across nested calls. Guest pointers are invocation-local
// indices; strings/arrays in static fields are independently bounded.
struct Frame<'a> {
    image: &'a Image,
    fields: &'a mut Vec<Option<Slot>>,
    remaining: usize,
    steps: usize,
    handles: Vec<Option<Vec<u8>>>,
    gui: crate::gui::Gui,
    length: i32,
}
impl<'a> Frame<'a> {
    fn new(image: &'a Image, fields: &'a mut Vec<Option<Slot>>) -> Self {
        Self {
            image,
            fields,
            remaining: 32 * 1024 * 1024,
            steps: 100_000,
            handles: vec![None],
            gui: crate::gui::Gui::default(),
            length: 0,
        }
    }
    fn charge(&mut self, bytes: usize) -> Result<()> {
        self.remaining = self
            .remaining
            .checked_sub(bytes)
            .context("CLI data budget")?;
        Ok(())
    }
    fn call(&mut self, id: usize, args: Vec<Value>, depth: usize) -> Result<Option<Value>> {
        self.call_in(self.image, id, args, depth)
    }
    fn call_in(
        &mut self,
        image: &'a Image,
        id: usize,
        args: Vec<Value>,
        depth: usize,
    ) -> Result<Option<Value>> {
        ensure!(depth < 24, "CLI recursion limit");
        let method = token(&image.methods, id, 6)?;
        let sig = &method.sig;
        sig.validate(&args)?;
        let mut locals = method.locals.clone();
        let mut stack = Vec::new();
        let mut pc = 0;
        loop {
            self.steps = self.steps.checked_sub(1).context("CLI instruction limit")?;
            ensure!(stack.len() <= method.max_stack, "CLI stack limit");
            let Op { code, operand } = *method.code.get(pc).context("missing CLI return")?;
            pc += 1;
            let n = operand as usize;
            match code {
                0 => {}
                2..=5 | 0x0e => {
                    let i = if code == 0x0e { n } else { (code - 2) as usize };
                    stack.push(args.get(i).context("missing CLI argument")?.clone());
                }
                6..=9 | 0x11 | 0x12 => {
                    let i = if code >= 0x11 { n } else { (code - 6) as usize };
                    let value = locals.get(i).context("missing CLI local")?.value.clone();
                    // The only supported by-address local use is read-only Int32.ToString.
                    if code == 0x12 {
                        value.num()?;
                    }
                    stack.push(value);
                }
                10..=13 | 0x13 => {
                    let i = if code == 0x13 {
                        n
                    } else {
                        (code - 10) as usize
                    };
                    let slot = locals.get_mut(i).context("missing CLI local")?;
                    let value = pop(&mut stack)?;
                    ensure!(slot.kind.accepts(&value), "invalid CLI local assignment");
                    slot.value = value;
                }
                0x14 => stack.push(Value::Null),
                0x15..=0x1e => stack.push(Value::Num(code as i32 - 0x16)),
                0x1f | 0x20 => stack.push(Value::Num(operand)),
                0x25 => stack.push(stack.last().context("empty CLI stack")?.clone()),
                0x26 => {
                    pop(&mut stack)?;
                }
                0x73 => {
                    // newobj consumes only the explicit constructor arguments.
                    // No guest type is ever instantiated by the host runtime.
                    let ctor = token(&image.external, n, 10)?;
                    let signature = ctor.sig.as_ref().context("unsupported CLI constructor")?;
                    let start = stack
                        .len()
                        .checked_sub(signature.args.len())
                        .context("bad CLI constructor")?;
                    let builder = self.string_builder(ctor, signature, &stack[start..])?;
                    stack.truncate(start);
                    stack.push(builder);
                }
                0x28 | 0x6f => {
                    let external = if n >> 24 == 10 {
                        Some(token(&image.external, n, 10)?)
                    } else {
                        None
                    };
                    let signature = match external {
                        Some(m) => m.sig.as_ref().context("unsupported CLI member signature")?,
                        None => &token(&image.methods, n, 6)?.sig,
                    };
                    let count = signature.args.len() + signature.instance as usize;
                    ensure!(
                        stack.len() >= count && (code == 0x28 || signature.instance),
                        "bad CLI call"
                    );
                    let params = stack.split_off(stack.len() - count);
                    let result = match external {
                        Some(m) => {
                            signature.validate(&params)?;
                            if let Some((index, target)) = m.target {
                                let peer = image
                                    .libraries
                                    .get(index)
                                    .context("missing approved CLI library")?;
                                self.call_in(peer, target, params, depth + 1)?
                            } else {
                                self.builtin(m, &params)?
                            }
                        }
                        None => self.call_in(image, n, params, depth + 1)?,
                    };
                    if let Some(value) = result {
                        ensure!(signature.ret.accepts(&value), "unexpected CLI result");
                        stack.push(value);
                    } else {
                        ensure!(signature.ret == Kind::Void, "missing CLI result");
                    }
                }
                0x2a => {
                    if sig.ret == Kind::Void {
                        ensure!(stack.is_empty(), "unexpected CLI return");
                        return Ok(None);
                    }
                    ensure!(
                        stack.len() == 1 && sig.ret.accepts(&stack[0]),
                        "invalid CLI return"
                    );
                    return Ok(stack.pop());
                }
                0x2b..=0x44 => {
                    let branch = if code >= 0x38 {
                        code - 0x38
                    } else {
                        code - 0x2b
                    };
                    let take = match branch {
                        0 => true,
                        1 => !pop(&mut stack)?.truth(),
                        2 => pop(&mut stack)?.truth(),
                        _ => compare(&mut stack, branch)?,
                    };
                    if take {
                        pc = n;
                    }
                }
                0x4a => {
                    ensure!(
                        matches!(pop(&mut stack)?, Value::RefInt),
                        "invalid length reference"
                    );
                    stack.push(Value::Num(self.length));
                }
                0x54 => {
                    let size = pop(&mut stack)?.num()?;
                    ensure!(
                        matches!(pop(&mut stack)?, Value::RefInt),
                        "invalid length reference"
                    );
                    self.length = size;
                }
                0x58..=0x64 => {
                    let b = pop(&mut stack)?.num()?;
                    let a = pop(&mut stack)?.num()?;
                    stack.push(Value::Num(match code {
                        0x58 => a.wrapping_add(b),
                        0x59 => a.wrapping_sub(b),
                        0x5a => a.wrapping_mul(b),
                        0x5b => a.checked_div(b).context("bad CLI division")?,
                        0x5c => (a as u32)
                            .checked_div(b as u32)
                            .context("bad CLI division")? as i32,
                        0x5d => a.checked_rem(b).context("bad CLI remainder")?,
                        0x5e => (a as u32)
                            .checked_rem(b as u32)
                            .context("bad CLI remainder")? as i32,
                        0x5f => a & b,
                        0x60 => a | b,
                        0x61 => a ^ b,
                        0x62 => a.wrapping_shl(b as u32),
                        0x63 => a.wrapping_shr(b as u32),
                        _ => (a as u32).wrapping_shr(b as u32) as i32,
                    }));
                }
                0x65 | 0x66 | 0x69 | 0x6d | 0xd1..=0xd3 | 0xe0 => {
                    let x = pop(&mut stack)?.num()?;
                    stack.push(Value::Num(match code {
                        0x65 => x.wrapping_neg(),
                        0x66 => !x,
                        0xd1 => x as u16 as i32,
                        0xd2 => x as u8 as i32,
                        _ => x,
                    }));
                }
                0x72 => stack.push(image.literal(n, &mut self.remaining)?),
                0x7e if n >> 24 == 10 => {
                    let field = token(&image.external, n, 10)?;
                    ensure!(field.sig.is_none(), "unexpected CLI member");
                    stack.push(match (field.owner.as_str(), field.name.as_str()) {
                        ("System.IntPtr", "Zero") => Value::Ptr(0),
                        ("System.String", "Empty") => Value::Text(Rc::from("")),
                        _ => bail!("unsupported external CLI field"),
                    });
                }
                0x7e => stack.push(token(self.fields, n, 4)?.value.clone()),
                0x7f => stack.push(Value::Num(token(self.fields, n, 4)?.value.num()?)),
                0x116 => {
                    ensure!(
                        n >> 24 == 1
                            && n & 0xffffff != 0
                            && image
                                .types
                                .get((n & 0xffffff) - 1)
                                .is_some_and(|name| name == "System.Int32")
                            && method.code.get(pc).is_some_and(|next| next.code == 0x6f),
                        "unsupported CLI constrained call"
                    );
                    stack.last().context("empty CLI stack")?.num()?;
                }
                0x80 => {
                    let v = pop(&mut stack)?;
                    let slot = token(self.fields, n, 4)?;
                    // A handle belongs only to its original invocation. It must
                    // never persist in a field and alias a later packet.
                    let can_persist = match &v {
                        Value::Num(_) | Value::Null | Value::Encoding(_) => true,
                        Value::Text(s) => s.len() <= 32768,
                        Value::Bytes(b) => b.borrow().len() <= 32768,
                        // Mutable builders can grow after assignment. Keep them
                        // within the request and its allocation budget.
                        Value::Ptr(_) | Value::LengthPtr | Value::RefInt | Value::Builder(_) => {
                            false
                        }
                    };
                    ensure!(
                        can_persist && slot.kind.accepts(&v),
                        "unsupported CLI static storage"
                    );
                    self.fields[(n & 0xffffff) - 1] = Some(Slot {
                        kind: slot.kind,
                        value: v,
                    });
                }
                0x8c | 0x8d => {
                    ensure!(n >> 24 == 1 && n & 0xffffff != 0, "unknown CLI array type");
                    let ty = image
                        .types
                        .get((n & 0xffffff) - 1)
                        .context("unknown CLI type")?;
                    if code == 0x8c {
                        ensure!(ty == "System.Int32", "unsupported CLI box");
                        stack.last().context("empty CLI stack")?.num()?;
                    } else {
                        let len = pop(&mut stack)?.num()? as usize;
                        ensure!(
                            ty == "System.Byte" && len <= MAX_PACKET,
                            "unsupported CLI array"
                        );
                        self.charge(len)?;
                        stack.push(Value::bytes(vec![0; len]));
                    }
                }
                0x8e => {
                    let v = pop(&mut stack)?;
                    stack.push(Value::Num(v.array()?.borrow().len() as i32));
                }
                0x90 | 0x91 => {
                    let i = pop(&mut stack)?.num()? as usize;
                    let a = pop(&mut stack)?;
                    let b = *a.array()?.borrow().get(i).context("bad CLI index")?;
                    stack.push(Value::Num(if code == 0x90 {
                        b as i8 as i32
                    } else {
                        b as i32
                    }));
                }
                0x9c => {
                    let b = pop(&mut stack)?.num()? as u8;
                    let i = pop(&mut stack)?.num()? as usize;
                    let a = pop(&mut stack)?;
                    *a.array()?
                        .borrow_mut()
                        .get_mut(i)
                        .context("bad CLI index")? = b;
                }
                0x101..=0x105 => {
                    let value = compare(&mut stack, [3, 5, 10, 7, 12][(code - 0x101) as usize])?;
                    stack.push(Value::Num(value as i32));
                }
                _ => bail!("unsupported CLI operation"),
            }
        }
    }
}

fn compare(s: &mut Vec<Value>, op: u16) -> Result<bool> {
    let b = pop(s)?;
    let a = pop(s)?;
    if let (Value::Num(x), Value::Num(y)) = (&a, &b) {
        let ord = if op >= 9 {
            (*x as u32).cmp(&(*y as u32))
        } else {
            x.cmp(y)
        };
        return Ok(match op {
            3 => x == y,
            4 | 9 => ord.is_ge(),
            5 | 10 => ord.is_gt(),
            6 | 11 => ord.is_le(),
            7 | 12 => ord.is_lt(),
            8 => x != y,
            _ => bail!("invalid CLI comparison"),
        });
    }
    ensure!(matches!(op, 3 | 8 | 10), "unsupported reference comparison");
    let same = match (&a, &b) {
        (Value::Null, Value::Null) => true,
        (Value::Null, _) | (_, Value::Null) => false,
        (Value::Ptr(x), Value::Ptr(y)) => x == y,
        (Value::LengthPtr, Value::LengthPtr) => true,
        (Value::LengthPtr, Value::Ptr(_)) | (Value::Ptr(_), Value::LengthPtr) => false,
        (Value::Bytes(x), Value::Bytes(y)) => Rc::ptr_eq(x, y),
        (Value::Builder(x), Value::Builder(y)) => Rc::ptr_eq(x, y),
        (Value::Text(x), Value::Text(y)) => Rc::ptr_eq(x, y),
        _ => bail!("unsupported reference comparison"),
    };
    Ok(if op == 3 { same } else { !same })
}

enum Abi {
    Text,
    Bytes,
    Pointer,
    PointerCell,
}
pub struct Module {
    image: Image,
    abi: Abi,
    request: usize,
    load: Option<usize>,
    unload: Option<usize>,
    ctor: Option<usize>,
    fields: Vec<Option<Slot>>,
    loaded: bool,
}

impl Module {
    pub fn open(file: &str, bytes: &[u8], libraries: Vec<(String, Vec<u8>)>) -> Result<Self> {
        let mut image = Image::parse(bytes)?;
        image.link(file, libraries)?;
        let mut methods = image
            .methods
            .iter()
            .enumerate()
            .filter_map(|(i, m)| m.as_ref().map(|m| (0x06000001 + i, m)));
        let mut requests = methods
            .clone()
            .filter(|(_, m)| m.public && m.name.eq_ignore_ascii_case("request"));
        let (request, method) = requests
            .next()
            .context("missing public static CLI request")?;
        ensure!(requests.next().is_none(), "ambiguous CLI request");
        let abi = match (method.sig.args.as_slice(), method.sig.ret) {
            ([Kind::Text], Kind::Text) => Abi::Text,
            ([Kind::Bytes], Kind::Bytes) => Abi::Bytes,
            ([Kind::Ptr, Kind::RefInt], Kind::Ptr) => Abi::Pointer,
            ([Kind::Ptr, Kind::Ptr], Kind::Ptr) => Abi::PointerCell,
            _ => bail!("unsupported CLI request signature"),
        };
        let mut load = None;
        let mut unload = None;
        let mut ctor = None;
        for (id, m) in methods.by_ref() {
            if m.name == ".cctor" {
                ensure!(
                    m.owner == method.owner
                        && ctor.is_none()
                        && m.sig.args.is_empty()
                        && m.sig.ret == Kind::Void,
                    "unsupported CLI class initializer"
                );
                ctor = Some(id);
            } else if m.public && m.owner == method.owner {
                match m.name.to_ascii_lowercase().as_str() {
                    "load" | "loadu" => {
                        ensure!(
                            m.sig.ret == Kind::Bool
                                && matches!(
                                    m.sig.args.as_slice(),
                                    [Kind::Text] | [Kind::Ptr, Kind::Int]
                                ),
                            "unsupported CLI load signature"
                        );
                        if let Some(prev) = load {
                            let old = token(&image.methods, prev, 6)?;
                            ensure!(
                                !old.name.eq_ignore_ascii_case(&m.name),
                                "ambiguous CLI load"
                            );
                            if old.name.eq_ignore_ascii_case("loadu") {
                                continue;
                            }
                        }
                        load = Some(id);
                    }
                    "unload" => {
                        ensure!(
                            unload.is_none()
                                && m.sig.args.is_empty()
                                && matches!(m.sig.ret, Kind::Bool | Kind::Void),
                            "unsupported CLI unload signature"
                        );
                        unload = Some(id);
                    }
                    _ => {}
                }
            }
        }
        let fields = image.initial.clone();
        Ok(Self {
            image,
            abi,
            request,
            load,
            unload,
            ctor,
            fields,
            loaded: false,
        })
    }
    pub fn initialize(&mut self) -> Result<bool> {
        ensure!(!self.loaded, "CLI already loaded");
        self.fields.clone_from(&self.image.initial);
        let mut frame = Frame::new(&self.image, &mut self.fields);
        if let Some(init) = self.ctor {
            frame.call(init, vec![], 0)?;
        }
        let mut loaded = true;
        if let Some(id) = self.load {
            let path = crate::vm::DLL_DIR;
            let args = if token(&self.image.methods, id, 6)?.sig.args.len() == 1 {
                vec![Value::Text(Rc::from(path))]
            } else {
                vec![
                    frame.allocate(path.as_bytes().to_vec())?,
                    Value::Num(path.len() as i32),
                ]
            };
            loaded = frame
                .call(id, args, 0)?
                .context("missing CLI load result")?
                .truth();
        }
        self.loaded = loaded;
        Ok(loaded)
    }
    pub fn execute(&mut self, bytes: &[u8], allow_dialog: bool) -> Result<Vec<u8>> {
        ensure!(
            self.loaded && bytes.len() <= MAX_PACKET,
            "inactive CLI or request too large"
        );
        let mut frame = Frame::new(&self.image, &mut self.fields);
        frame.gui.enabled = allow_dialog;
        let args = match self.abi {
            Abi::Text => vec![Value::Text(Rc::from(std::str::from_utf8(bytes)?))],
            Abi::Bytes => vec![Value::bytes(bytes.to_vec())],
            Abi::Pointer | Abi::PointerCell => {
                frame.length = bytes.len() as i32;
                let length = if matches!(self.abi, Abi::PointerCell) {
                    Value::LengthPtr
                } else {
                    Value::RefInt
                };
                vec![frame.allocate(bytes.to_vec())?, length]
            }
        };
        let result = frame
            .call(self.request, args, 0)?
            .context("missing CLI reply")?;
        Ok(match result {
            Value::Text(s) if s.len() <= MAX_PACKET => s.as_bytes().to_vec(),
            Value::Bytes(b) if b.borrow().len() <= MAX_PACKET => b.borrow().clone(),
            Value::Null => Vec::new(),
            Value::LengthPtr => bail!("invalid CLI length pointer return"),
            Value::Ptr(0) if frame.length == 0 => Vec::new(),
            Value::Ptr(p) if (0..=MAX_PACKET as i32).contains(&frame.length) => frame
                .memory(p)?
                .get(..frame.length as usize)
                .context("invalid CLI reply length")?
                .to_vec(),
            _ => bail!("bad CLI reply"),
        })
    }
    pub fn detach(&mut self) -> Result<bool> {
        if !std::mem::take(&mut self.loaded) {
            return Ok(true);
        }
        if let Some(id) = self.unload {
            let mut frame = Frame::new(&self.image, &mut self.fields);
            if let Some(v) = frame.call(id, vec![], 0)? {
                return Ok(v.truth());
            }
        }
        Ok(true)
    }
}
