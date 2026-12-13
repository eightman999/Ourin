//! A single-threaded, per-DLL guest. No guest pointer is a host pointer.
mod crt;
mod display;
pub(crate) mod events;
mod winformat;

use crate::{
    files::Files,
    heap,
    image::{Cpu, Image, RETURN},
    MAX_FRAME,
};
use anyhow::{bail, ensure, Context, Result};
use std::sync::mpsc::{self, RecvTimeoutError, Sender};
use std::{
    collections::BTreeMap,
    time::{Duration, Instant},
};
use unicorn_engine::{Prot, RegisterX86 as R};

const STACK: u64 = 0x3000_0000;
const STACK_END: u64 = STACK + 0x20_0000;
const TEB: u64 = 0x7ffb_0000;
pub(crate) const TLS_VECTOR: u64 = TEB + 0x3000;
const GDT: u64 = TEB + 0x4000;
const RW: Prot = Prot(Prot::READ.0 | Prot::WRITE.0);
pub const DLL_DIR: &str = "C:\\Ourin\\Module\\";
pub const INVALID32: u64 = u32::MAX as u64;
const REG_ARGS: [R; 4] = [R::RCX, R::RDX, R::R8, R::R9];
const CALL_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_API_CALLS: usize = 2_000_000;

// A single external deadline for each whole guest call, including loops
// that never reach an API. Counting every translated instruction made
// ordinary dictionary loads spend most of their time inside a CPU hook.
fn watchdog() -> Result<Sender<Option<Instant>>> {
    let (send, receive) = mpsc::channel();
    std::thread::Builder::new()
        .name("guest deadline".into())
        .spawn(move || {
            let mut end: Option<Instant> = None;
            loop {
                let message = if let Some(until) = end {
                    receive.recv_timeout(until.saturating_duration_since(Instant::now()))
                } else {
                    receive.recv().map_err(|_| RecvTimeoutError::Disconnected)
                };
                match message {
                    Ok(next) => end = next,
                    Err(RecvTimeoutError::Disconnected) => break,
                    Err(RecvTimeoutError::Timeout) => {
                        eprintln!("[Ourin DLL] guest call deadline");
                        std::process::exit(13);
                    }
                }
            }
        })?;
    Ok(send)
}

pub struct Vm {
    pub(crate) cpu: Cpu,
    pub(crate) deps: crate::dependencies::Dependencies,
    pub gui: crate::gui::Gui,
    pub image: Image,
    pub heap: heap::Heap,
    pub files: Files,
    pub(crate) events: events::Events,
    pub last_error: u32,
    pub tls: BTreeMap<u32, u64>,
    crt_locks: [u32; 64],
    token_next: u64,
    pub exception_filter: u64,
    in_callback: bool,
    deadline: Sender<Option<Instant>>,
    call_end: Option<Instant>,
    pub filename: String,
    pub launched: Instant,
}

impl Vm {
    pub fn new(bytes: &[u8], filename: &str, files: Files) -> Result<Self> {
        Self::with_dependencies(bytes, filename, files, vec![])
    }

    pub fn with_dependencies(
        bytes: &[u8],
        filename: &str,
        mut files: Files,
        dependencies: Vec<(String, Vec<u8>)>,
    ) -> Result<Self> {
        let occupied = vec![
            STACK..STACK_END,
            heap::BASE..heap::BASE + heap::SIZE,
            TEB..GDT + 4096,
        ];
        let (mut image, mut cpu, deps) =
            crate::dependencies::Dependencies::prepare(bytes, filename, &dependencies, occupied)?;
        let shared = !dependencies.is_empty();
        for (name, data) in dependencies {
            files.catalog.attach_library(&name, data, &files.store)?;
        }
        for range in [
            STACK..STACK_END,
            heap::BASE..heap::BASE + heap::SIZE,
            TEB..GDT,
        ] {
            cpu.mem_map(range.start, range.end - range.start, RW)?;
            image.writable.push(range);
        }
        // Windows runtimes use the thread information block even when no
        // extra threads are created. Initialize the segment and stack bounds.
        if image.is64 {
            cpu.reg_write(R::GS_BASE, TEB)?;
        } else {
            cpu.mem_map(GDT, 4096, Prot::READ)?;
            let mut gdtr = [0u8; 24];
            gdtr[8..16].copy_from_slice(&GDT.to_le_bytes());
            gdtr[16..20].copy_from_slice(&31u32.to_le_bytes());
            cpu.reg_write_long(R::GDTR, &gdtr)?;
            let fs = 0x0040_9200_0000_3fffu64 | ((TEB & 0xff_ffff) << 16) | ((TEB >> 24) << 56);
            cpu.mem_write(GDT + 8, &0x00cf_9200_0000_ffffu64.to_le_bytes())?;
            cpu.mem_write(GDT + 16, &fs.to_le_bytes())?;
            for reg in [R::DS, R::ES, R::SS] {
                cpu.reg_write(reg, 8)?;
            }
            cpu.reg_write(R::FS, 16)?;
        }
        let mut vm = Self {
            cpu,
            deps,
            gui: Default::default(),
            image,
            heap: heap::Heap::new(shared),
            files,
            events: Default::default(),
            last_error: 0,
            tls: BTreeMap::new(),
            crt_locks: [0; 64],
            token_next: 0,
            exception_filter: 0,
            in_callback: false,
            filename: format!("{DLL_DIR}{filename}"),
            launched: Instant::now(),
            deadline: watchdog()?,
            call_end: None,
        };
        let word = vm.width();
        for (i, value) in [
            (0, vm.invalid()),
            (1, STACK_END),
            (2, STACK),
            (6, TEB),
            (11, TLS_VECTOR), // FS:[0x2c] on x86, GS:[0x58] on x64
            (12, TEB + 0x1000),
        ] {
            vm.write_ptr(TEB + i * word, value)?;
        }
        vm.write_ptr(TEB + 0x1000 + 2 * word, vm.image.base)?;
        vm.write_ptr(TEB + 0x1000 + 6 * word, 1)?;
        vm.write(TEB + 0x2000, b"ourin.exe\0\0")?;
        vm.write(TEB + 0x2100, &encode("ourin.exe\0", true))?;
        Ok(vm)
    }

    pub fn invalid(&self) -> u64 {
        if self.image.is64 {
            u64::MAX
        } else {
            INVALID32
        }
    }
    fn width(&self) -> u64 {
        if self.image.is64 {
            8
        } else {
            4
        }
    }
    pub fn command_line(&self, wide: bool) -> u64 {
        TEB + if wide { 0x2100 } else { 0x2000 }
    }

    pub fn read(&self, addr: u64, size: usize) -> Result<Vec<u8>> {
        ensure!(
            size <= MAX_FRAME && addr.checked_add(size as u64).is_some(),
            "invalid guest read"
        );
        if size == 0 {
            return Ok(Vec::new());
        }
        Ok(self.cpu.mem_read_as_vec(addr, size)?)
    }

    pub fn writable(&self, addr: u64, size: u64) -> bool {
        self.image
            .writable
            .iter()
            .any(|r| addr >= r.start && addr < r.end && size <= r.end - addr)
            || self.deps.writable(addr, size)
    }

    pub fn write(&mut self, addr: u64, bytes: &[u8]) -> Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        ensure!(
            self.writable(addr, bytes.len() as u64),
            "invalid guest write"
        );
        Ok(self.cpu.mem_write(addr, bytes)?)
    }

    pub fn word(&self, addr: u64) -> Result<u32> {
        let mut data = [0u8; 4];
        self.cpu.mem_read(addr, &mut data)?;
        Ok(u32::from_le_bytes(data))
    }

    pub fn write_u32(&mut self, addr: u64, v: u32) -> Result<()> {
        self.write(addr, &v.to_le_bytes())
    }

    pub fn write_ptr(&mut self, addr: u64, v: u64) -> Result<()> {
        self.write(addr, &v.to_le_bytes()[..self.width() as usize])
    }

    pub fn string(&self, addr: u64, wide: bool) -> Result<String> {
        // Never scan past a guest page or the 32K character limit.
        let step = if wide { 2 } else { 1 };
        let mut buf = Vec::new();
        while buf.len() < 32768 * step {
            let at = addr
                .checked_add(buf.len() as u64)
                .context("invalid string address")?;
            let count = ((4096 - (at as usize & 4095)).min(512) / step * step).max(step);
            let block = self.read(at, count)?;
            if let Some(n) = block
                .chunks_exact(step)
                .position(|unit| unit.iter().all(|b| *b == 0))
            {
                buf.extend_from_slice(&block[..n * step]);
                return if wide {
                    Ok(String::from_utf16(
                        &buf.chunks_exact(2)
                            .map(|u| u16::from_le_bytes([u[0], u[1]]))
                            .collect::<Vec<_>>(),
                    )?)
                } else {
                    Ok(encoding_rs::SHIFT_JIS
                        .decode_without_bom_handling_and_without_replacement(&buf)
                        .context("invalid ANSI string")?
                        .into_owned())
                };
            }
            buf.extend_from_slice(&block);
        }
        bail!("unterminated guest string")
    }

    pub fn alloc(&mut self, size: u64, zeroed: bool) -> Result<u64> {
        let Some(ptr) = self.heap.alloc(size) else {
            self.last_error = 8;
            return Ok(0);
        };
        if zeroed {
            let zeros = [0u8; 4096];
            for i in (0..size).step_by(4096) {
                self.write(ptr + i, &zeros[..(size - i).min(4096) as usize])?;
            }
        }
        Ok(ptr)
    }

    pub fn buffer(&mut self, bytes: &[u8]) -> Result<u64> {
        let p = self.alloc(bytes.len() as u64 + 1, false)?;
        ensure!(p != 0, "guest memory limit");
        self.write(p, bytes)?;
        self.write(p + bytes.len() as u64, &[0])?;
        Ok(p)
    }

    pub fn realloc(&mut self, ptr: u64, size: u64, zeroed: bool) -> Result<u64> {
        let Some(old) = self.heap.size(ptr) else {
            return Ok(0);
        };
        let new = self.alloc(size, zeroed)?;
        if new != 0 {
            let count = old.min(size);
            for offset in (0..count).step_by(65536) {
                let b = self.read(ptr + offset, (count - offset).min(65536) as usize)?;
                self.write(new + offset, &b)?;
            }
            self.heap.release(ptr);
        }
        Ok(new)
    }

    pub fn call(&mut self, entry: u64, args: &[u64]) -> Result<u64> {
        self.call_with_timeout(entry, args, CALL_TIMEOUT, MAX_API_CALLS)
    }

    /// A deferred raise may initialize the next story phase via a second
    /// dictionary engine. The host requests this per call. Preserve API limits.
    pub fn deferred_request(&mut self, entry: u64, args: &[u64]) -> Result<u64> {
        ensure!(!self.deps.is_empty(), "missing deferred dependency");
        self.call_with_timeout(entry, args, Duration::from_secs(20), MAX_API_CALLS)
    }

    pub fn load_with_dictionaries(&mut self, entry: u64, args: &[u64]) -> Result<u64> {
        // The parent's load may initialize a second full dictionary through
        // a SAORI. Keep one wall-clock deadline and the normal request cap.
        let (seconds, limit) = if self.deps.is_empty() {
            (28, MAX_API_CALLS)
        } else {
            // Leave two seconds inside the parent's 60 s startup budget for
            // the pipe transfers, mapping and the remaining initialization.
            (58, 2 * MAX_API_CALLS)
        };
        self.call_with_timeout(entry, args, Duration::from_secs(seconds), limit)
    }

    fn call_with_timeout(
        &mut self,
        entry: u64,
        args: &[u64],
        timeout: Duration,
        limit: usize,
    ) -> Result<u64> {
        self.call_end = Some(Instant::now() + timeout);
        self.deadline.send(self.call_end)?;
        let result = self.run(entry, args, STACK_END, limit);
        self.call_end = None;
        self.deadline.send(None)?;
        result
    }

    // A trusted host interaction gets a separate bounded wait. Guest CPU time
    // spent before the dialog is never granted again, including on errors.
    pub(crate) fn with_dialog_time<T>(
        &mut self,
        interaction: impl FnOnce() -> Result<T>,
    ) -> Result<T> {
        let remaining = self
            .call_end
            .context("dialog outside guest call")?
            .checked_duration_since(Instant::now())
            .context("guest call deadline")?;
        ensure!(!remaining.is_zero(), "guest call deadline");
        self.deadline
            .send(Some(Instant::now() + Duration::from_secs(65)))?;
        let result = interaction();
        self.call_end = Some(Instant::now() + remaining);
        self.deadline.send(self.call_end)?;
        result
    }

    // LoadLibrary/FreeLibrary are already inside a deadline. Preserve the
    // suspended CPU state and use the free space below the Win32 call frame.
    pub(crate) fn nested_call(&mut self, entry: u64, args: &[u64]) -> Result<u64> {
        let saved = self.cpu.context_init()?;
        let stack = self
            .cpu
            .reg_read(if self.image.is64 { R::RSP } else { R::ESP })?
            & !15;
        ensure!(
            (STACK + 0x1000..STACK_END).contains(&stack),
            "callback stack exhausted"
        );
        let value = self.run(entry, args, stack, MAX_API_CALLS)?;
        self.cpu.context_restore(&saved)?;
        Ok(value)
    }

    // Invoke a locale enumerator inside this CPU, below the suspended guest
    // stack frame. Only the callback's writes to guest memory survive.
    pub fn enum_locales(&mut self, callback: u64, wide: bool) -> Result<()> {
        ensure!(!self.in_callback, "nested locale callback");
        self.in_callback = true;
        for locale in ["00000411\0", "00000409\0"] {
            self.write(TEB + 0x2200, &encode(locale, wide))?;
            let result = self.nested_call(callback, &[TEB + 0x2200])?;
            if result as u32 == 0 {
                break;
            }
        }
        self.in_callback = false;
        Ok(())
    }

    // The x86 guest uses cdecl for the exported API and stdcall for kernel32.
    // x64 callers reserve four shadow slots after the return address.
    fn run(&mut self, entry: u64, args: &[u64], ceiling: u64, limit: usize) -> Result<u64> {
        let (ip, sp, ax) = if self.image.is64 {
            (R::RIP, R::RSP, R::RAX)
        } else {
            (R::EIP, R::ESP, R::EAX)
        };
        let word = self.width();
        let stack = ceiling - 0x100 - word;
        self.cpu.reg_write(sp, stack)?;
        self.cpu.reg_write(R::EFLAGS, 0x202)?;
        self.write_ptr(stack, RETURN)?;
        for (i, &value) in args.iter().enumerate() {
            if self.image.is64 && i < 4 {
                self.cpu.reg_write(REG_ARGS[i], value)?;
            } else {
                self.write_ptr(stack + (i as u64 + 1) * word, value)?;
            }
        }
        let mut pc = entry;
        for _ in 0..limit {
            self.cpu.emu_start(pc, 0, 0, 0).with_context(|| {
                format!(
                    "guest CPU stopped at {:#x}",
                    self.cpu.reg_read(ip).unwrap_or(0)
                )
            })?;
            pc = self.cpu.reg_read(ip)?;
            if pc == RETURN {
                return Ok(self.cpu.reg_read(ax)?);
            }
            let (lib, name) = self
                .image
                .api(pc)
                .context("guest instruction limit")?
                .clone();
            let top = self.cpu.reg_read(sp)?;
            ensure!(
                (STACK..STACK_END - 13 * word).contains(&top),
                "invalid API stack"
            );
            let mut frame = [0u8; 13 * 8];
            self.cpu.mem_read(top, &mut frame[..13 * word as usize])?;
            let slot = |i: usize| {
                if self.image.is64 {
                    u64::from_le_bytes(frame[i * 8..i * 8 + 8].try_into().unwrap())
                } else {
                    u64::from(u32::from_le_bytes(
                        frame[i * 4..i * 4 + 4].try_into().unwrap(),
                    ))
                }
            };
            let mut a = [0; 12];
            for (i, arg) in a.iter_mut().enumerate() {
                *arg = if self.image.is64 && i < 4 {
                    self.cpu.reg_read(REG_ARGS[i])?
                } else {
                    slot(i + 1)
                };
            }
            pc = slot(0);
            let (value, argc) = if lib == "kernel32.dll"
                || lib == "kernelbase.dll"
                || lib.starts_with("api-ms-win-core-")
            {
                crate::kernel::invoke(self, &name, &a)?
            } else if lib == "msvcrt.dll" {
                // The C caller owns the arguments on both x86 and x64.
                (crt::invoke(self, &name, &a)?, 0)
            } else if lib == "user32.dll" && matches!(name.as_str(), "FindWindowA" | "FindWindowW")
            {
                (0, 2) // the guest cannot see any windows
            } else if lib == "user32.dll" && matches!(name.as_str(), "wsprintfA" | "wsprintfW") {
                // Variadic WINAPIV uses cdecl. Only the return address is popped.
                (winformat::invoke(self, &a, name.ends_with('W'))?, 0)
            } else if lib == "user32.dll" && matches!(name.as_str(), "LoadStringA" | "LoadStringW")
            {
                (
                    crate::resources::load_string(self, &a, name.ends_with('W'))?,
                    4,
                )
            } else {
                let result = if lib == "user32.dll" {
                    match display::invoke(self, &name, &a)? {
                        Some(result) => Some(result),
                        None => crate::gui::invoke(self, &name, &a)?,
                    }
                } else if lib == "gdi32.dll" {
                    crate::gui::invoke(self, &name, &a)?
                } else if lib == "comctl32.dll" {
                    crate::gui::common_controls(self, &name, &a)?
                } else {
                    None
                };
                result.with_context(|| {
                    let label: String = name
                        .chars()
                        .filter(|c| c.is_ascii_alphanumeric())
                        .take(64)
                        .collect();
                    format!("unsupported guest library call: {label}")
                })?
            };
            self.cpu.reg_write(ax, value)?;
            self.cpu.reg_write(
                sp,
                top + word + if self.image.is64 { 0 } else { argc as u64 * 4 },
            )?;
        }
        bail!("guest API call limit")
    }
}

pub fn encode(value: &str, wide: bool) -> Vec<u8> {
    if wide {
        value.encode_utf16().flat_map(u16::to_le_bytes).collect()
    } else {
        encoding_rs::SHIFT_JIS.encode(value).0.into_owned()
    }
}
