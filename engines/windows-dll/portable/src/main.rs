//! One UKADOC DLL per child process. Its image arrives on stdin after the
//! parent's check and is hashed again before even DllMain can run.
#![forbid(unsafe_code)]
mod catalog;
mod dependencies;
mod files;
mod gui;
mod heap;
mod image;
mod kernel;
mod managed;
mod nls;
mod resources;
mod saves;
mod static_tls;
mod vm;

use anyhow::{ensure, Context, Result};
use files::Files;
use saves::{Store, MAX_STATE};
use sha2::{Digest, Sha256};
use std::io::{self, Read, Write};
use vm::{Vm, DLL_DIR};

const MAX_FRAME: usize = 16 * 1024 * 1024;
const MAX_DLL: usize = 256 * 1024 * 1024;
const DEPENDENCIES: u8 = 8;
const MANAGED: u8 = 16;
const DIALOGS: u8 = 32;
const DATABASE: u8 = 64;
// Distinct from native DEPENDENCIES. Never reinterpret an old invalid
// combination of managed and native flags as a new managed permission.
const MANAGED_LIBRARIES: u8 = 128;
const SHELL_REQUEST: u32 = 0xffff_ffee;
const DEFERRED_REQUEST: u32 = 0xffff_ffed;

#[derive(Debug, PartialEq, Eq)]
enum RequestMode {
    Normal,
    Shell(Vec<u8>),
    Deferred,
}

fn read_size(input: &mut impl Read) -> Result<u32> {
    let mut prefix = [0u8; 4];
    input.read_exact(&mut prefix)?;
    Ok(u32::from_le_bytes(prefix))
}

fn read_frame(input: &mut impl Read, max: usize) -> Result<Vec<u8>> {
    let size = read_size(input)?;
    read_payload(input, size as usize, max)
}

fn read_payload(input: &mut impl Read, size: usize, max: usize) -> Result<Vec<u8>> {
    ensure!(size <= max, "frame too large");
    let mut data = vec![0; size];
    input.read_exact(&mut data)?;
    Ok(data)
}

fn read_request(input: &mut impl Read, linked: bool) -> Result<(Vec<u8>, RequestMode)> {
    let size = read_size(input)?;
    if size == DEFERRED_REQUEST {
        ensure!(linked, "unexpected deferred request");
        let packet = read_frame(input, MAX_FRAME)?;
        ensure!(!packet.is_empty(), "empty deferred request");
        return Ok((packet, RequestMode::Deferred));
    }
    if size != SHELL_REQUEST {
        return Ok((
            read_payload(input, size as usize, MAX_FRAME)?,
            RequestMode::Normal,
        ));
    }
    ensure!(linked, "unexpected shell request");
    let shell = read_frame(input, catalog::MAX_SHELL)?;
    ensure!(
        !shell.is_empty()
            && shell
                .iter()
                .all(|b| matches!(b, b' '..=b'~' | b'\r' | b'\n' | b'\t')),
        "invalid shell descriptor"
    );
    let packet = read_frame(input, MAX_FRAME)?;
    ensure!(!packet.is_empty(), "empty shell request");
    Ok((packet, RequestMode::Shell(shell)))
}

fn send(output: &mut impl Write, bytes: &[u8]) -> Result<()> {
    output.write_all(&(bytes.len() as u32).to_le_bytes())?;
    output.write_all(bytes)?;
    Ok(())
}

struct Module {
    vm: Vm,
    request: u64,
    multi: bool,
    instance: u64,
}

fn validate_state_exports(store: &Store, multi: bool, has: impl Fn(&str) -> bool) -> Result<()> {
    if store.is_shiori() || store.is_database() {
        ensure!(
            has(if multi { "multi_unload" } else { "unload" }),
            "private state needs a matching unload function"
        );
    }
    if store.is_shiori() {
        let (load, loadu) = if multi {
            ("multi_load", "multi_loadu")
        } else {
            ("load", "loadu")
        };
        ensure!(
            has(load) || has(loadu),
            "private save needs a matching load function"
        );
    }
    Ok(())
}

impl Module {
    fn open(vm: Vm) -> Self {
        let multi = !vm.image.exports.contains_key("request");
        let request = vm.image.exports[if multi { "multi_request" } else { "request" }];
        Self {
            vm,
            request,
            multi,
            instance: 0,
        }
    }

    fn initialize(&mut self, dictionaries: bool) -> Result<bool> {
        let vm = &mut self.vm;
        validate_state_exports(&vm.files.store, self.multi, |name| {
            vm.image.exports.contains_key(name)
        })?;
        // One dialog per IPC operation. TLS, DllMain and dependencies share
        // the same allowance with the module entry point.
        vm.gui.presented = false;
        vm.attach_dependencies()?;
        ensure!(
            vm.module_entry(None, true, false)?,
            "DllMain rejected the module"
        );
        let (unicode, ansi) = if self.multi {
            ("multi_loadu", "multi_load")
        } else {
            ("loadu", "load")
        };
        let Some(&load) = vm
            .image
            .exports
            .get(unicode)
            .or_else(|| vm.image.exports.get(ansi))
        else {
            return Ok(!self.multi && !vm.files.store.is_shiori());
        };
        // The virtual directory is ASCII in both the UTF-8 and OEM-932 ABI.
        let dir = vm.buffer(DLL_DIR.as_bytes())?;
        let args = [dir, DLL_DIR.len() as u64];
        let ret = if dictionaries {
            vm.load_with_dictionaries(load, &args)?
        } else {
            vm.call(load, &args)?
        } as u32;
        self.instance = u64::from(ret);
        Ok(if self.multi {
            (ret as i32) > 0
        } else {
            ret != 0
        })
    }

    fn execute(&mut self, bytes: &[u8], deferred: bool) -> Result<Vec<u8>> {
        let vm = &mut self.vm;
        vm.gui.presented = false;
        let input = vm.buffer(bytes)?;
        let length = vm.buffer(&(bytes.len() as u32).to_le_bytes())?;
        let args = [self.instance, input, length];
        let args = &args[usize::from(!self.multi)..];
        let reply = if deferred {
            vm.deferred_request(self.request, args)?
        } else {
            vm.call(self.request, args)?
        };
        let size = vm.word(length)? as usize;
        ensure!(vm.heap.release(length), "bad length pointer");
        if size == 0 && reply == 0 {
            return Ok(Vec::new());
        }
        let capacity = vm
            .heap
            .size(reply)
            .context("reply not allocated in guest heap")?;
        ensure!(
            size <= MAX_FRAME && size as u64 <= capacity,
            "invalid DLL response length"
        );
        let result = vm.read(reply, size)?;
        vm.heap.release(reply);
        Ok(result)
    }

    fn detach(&mut self, initialized: bool) -> Result<bool> {
        let mut unloaded = false;
        let vm = &mut self.vm;
        vm.gui.presented = false;
        if initialized {
            let name = if self.multi { "multi_unload" } else { "unload" };
            if let Some(&unload) = vm.image.exports.get(name) {
                let args = [self.instance];
                unloaded = vm.call(unload, &args[..usize::from(self.multi)])? as u32 != 0;
            }
        }
        vm.module_entry(None, false, false)?;
        vm.detach_dependencies()?;
        Ok(unloaded)
    }

    fn finish(&mut self, output: &mut impl Write, ok: bool) -> Result<()> {
        let unloaded = self.detach(ok)?;
        finish_output(output, &self.vm.files, ok, unloaded)
    }
}

fn finish_output(output: &mut impl Write, files: &Files, ok: bool, unloaded: bool) -> Result<()> {
    let store = &files.store;
    let snapshot = store.is_shiori() || store.is_database();
    let payload = if ok && unloaded && snapshot {
        files.snapshot()
    } else {
        vec![]
    };
    // An empty successful response means unchanged. Never let a dirty,
    // uncommitted save look like a successful no-op.
    let ok = ok && (!snapshot || unloaded) && !(files.pending_snapshot() && payload.is_empty());
    output.write_all(&(if ok { 0u32 } else { 8u32 }).to_le_bytes())?;
    if store.is_shared() {
        send(
            output,
            store
                .items
                .get(catalog::STATE)
                .map(Vec::as_slice)
                .unwrap_or_default(),
        )?;
    } else if ok && snapshot {
        send(output, &payload)?;
    }
    output.flush()?;
    Ok(())
}

// Snapshots follow private state and dictionaries. A dependency is never
// opened by path in the helper. Validate all hashes before DllMain can run.
fn read_dependencies(input: &mut impl Read) -> Result<Vec<(String, Vec<u8>)>> {
    let mut libraries = Vec::new();
    let mut remaining = 64 * 1024 * 1024;
    loop {
        let header = read_frame(input, 32 + 128)?;
        if header.is_empty() {
            ensure!(!libraries.is_empty(), "missing dependencies");
            return Ok(libraries);
        }
        ensure!(
            libraries.len() < 8 && header.len() > 32,
            "invalid dependency list"
        );
        let name = std::str::from_utf8(&header[32..])?;
        let bytes = read_frame(input, remaining.min(32 * 1024 * 1024))?;
        ensure!(
            !bytes.is_empty() && Sha256::digest(&bytes)[..] == header[..32],
            "changed dependency"
        );
        remaining -= bytes.len();
        libraries.push((name.to_owned(), bytes));
    }
}

// Managed assemblies never reach the native Windows ABI or receive host paths.
// A separately approved MessageBox can only be requested during Request.
fn run_managed(
    file: &str,
    bytes: Vec<u8>,
    libraries: Vec<(String, Vec<u8>)>,
    dialogs: bool,
    input: &mut impl Read,
    output: &mut impl Write,
) -> Result<()> {
    let mut module = managed::Module::open(file, &bytes, libraries)?;
    drop(bytes);
    let loaded = module.initialize()?;
    output.write_all(&(if loaded { 0u32 } else { 8u32 }).to_le_bytes())?;
    output.flush()?;
    if !loaded {
        return Ok(());
    }
    loop {
        let request = read_frame(input, 1024 * 1024)?;
        if request.is_empty() {
            let ok = module.detach()?;
            output.write_all(&(if ok { 0u32 } else { 8u32 }).to_le_bytes())?;
            output.flush()?;
            return Ok(());
        }
        let reply = module.execute(&request, dialogs)?;
        send(output, &reply)?;
        output.flush()?;
    }
}

fn run(input: &mut impl Read, output: &mut impl Write) -> Result<()> {
    let header = read_frame(input, 4096)?;
    ensure!(
        header.len() > 37
            && &header[..4] == b"ODL1"
            && (header[4] & !(DIALOGS | MANAGED_LIBRARIES) == MANAGED
                || header[4] & !(DIALOGS | 2) == DATABASE
                || matches!(header[4] & !(DEPENDENCIES | DIALOGS), 0..=3 | 6)),
        "bad handshake"
    );
    let shared = header[4] & 1 != 0;
    let shiori = header[4] & 4 != 0;
    let file = std::str::from_utf8(&header[37..])?;
    ensure!(
        file.to_ascii_lowercase().ends_with(".dll") && !file.contains(['/', '\\', ':', '\0']),
        "invalid module name"
    );
    let bytes = read_frame(
        input,
        if header[4] & MANAGED != 0 {
            32 * 1024 * 1024
        } else {
            MAX_DLL
        },
    )?;
    if Sha256::digest(&bytes)[..] != header[5..37] {
        output.write_all(&3u32.to_le_bytes())?;
        output.flush()?;
        return Ok(());
    }
    if header[4] & MANAGED != 0 {
        let libraries = if header[4] & MANAGED_LIBRARIES != 0 {
            read_dependencies(input)?
        } else {
            Vec::new()
        };
        return run_managed(
            file,
            bytes,
            libraries,
            header[4] & DIALOGS != 0,
            input,
            output,
        );
    }
    let database = if header[4] & DATABASE != 0 {
        ensure!(
            !file.eq_ignore_ascii_case("shared_value.dll"),
            "conflicting plugin storage"
        );
        Some(read_frame(input, 67)?)
    } else {
        None
    };
    let state = if shared || shiori || database.is_some() {
        read_frame(input, MAX_STATE)?
    } else {
        Vec::new()
    };
    let mut files = Files::new(if let Some(name) = database {
        Store::database(std::str::from_utf8(&name)?, &state)?
    } else if shiori {
        Store::shiori(file, &state)?
    } else {
        Store::legacy(shared, state)
    });
    let mut attached = false;
    if header[4] & 2 != 0 {
        loop {
            let item = read_frame(input, 32 + 512)?;
            if item.is_empty() {
                break;
            }
            ensure!(item.len() > 32, "missing dictionary name");
            let key = std::str::from_utf8(&item[32..])?;
            let data = read_frame(input, catalog::MAX_DICTIONARY)?;
            ensure!(
                Sha256::digest(&data)[..] == item[..32],
                "changed dictionary"
            );
            files.catalog.attach(key, data, &files.store)?;
            attached = true;
        }
        ensure!(!shiori || attached, "missing save dictionaries");
    }
    let mut vm = if header[4] & DEPENDENCIES != 0 {
        Vm::with_dependencies(&bytes, file, files, read_dependencies(input)?)?
    } else {
        Vm::new(&bytes, file, files)?
    };
    vm.gui.enabled = header[4] & DIALOGS != 0;
    let mut module = Module::open(vm);
    drop(bytes);
    if !module.initialize(header[4] & 2 != 0)? {
        return module.finish(output, false);
    }
    output.write_all(&0u32.to_le_bytes())?;
    output.flush()?;
    loop {
        let (bytes, mode) = read_request(input, attached && header[4] & DEPENDENCIES != 0)?;
        if bytes.is_empty() {
            return module.finish(output, true);
        }
        let with_shell = matches!(mode, RequestMode::Shell(_));
        let deferred = mode == RequestMode::Deferred;
        if let RequestMode::Shell(descriptor) = mode {
            let files = &mut module.vm.files;
            files.catalog.begin_shell(descriptor, &files.store);
        }
        let answer = module.execute(&bytes, deferred)?;
        send(output, &answer)?;
        if with_shell {
            send(output, &module.vm.files.finish_shell())?;
        }
        output.flush()?;
    }
}

fn main() {
    // A synchronous guest dialog can borrow stdin/stdout while a call is
    // active. Never keep a non-reentrant stdin lock across guest execution.
    if let Err(error) = run(&mut io::stdin(), &mut io::stdout()) {
        // Do not include request bodies, guest data, paths, or nested parser diagnostics.
        eprintln!("[Ourin DLL] {error}");
        std::process::exit(13);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_envelope_is_opt_in_bounded_and_does_not_consume_the_next_request() {
        let envelope = |shell: &[u8], request: &[u8]| {
            let mut packet = 0xffff_ffeeu32.to_le_bytes().to_vec();
            send(&mut packet, shell).unwrap();
            send(&mut packet, request).unwrap();
            packet
        };
        let shell = b"sakura.balloon.offsetx,20\r\nkero.balloon.offsety,272\r\n";
        let request = b"NOTIFY SHIORI/3.0\r\nID: OnNotifyShellInfo\r\n\r\n";
        let mut packet = envelope(shell, request);
        assert!(read_request(&mut packet.as_slice(), false).is_err());
        send(&mut packet, b"plain").unwrap();
        send(&mut packet, &[]).unwrap();
        let mut input = packet.as_slice();
        assert_eq!(
            read_request(&mut input, true).unwrap(),
            (request.to_vec(), RequestMode::Shell(shell.to_vec()))
        );
        assert_eq!(
            read_request(&mut input, true).unwrap(),
            (b"plain".to_vec(), RequestMode::Normal)
        );
        assert_eq!(
            read_request(&mut input, false).unwrap(),
            (vec![], RequestMode::Normal)
        );
        assert!(input.is_empty());
        for bad in [
            envelope(b"", request),
            envelope(shell, b""),
            envelope(b"a\0", request),
            envelope(&[0xff], request),
            envelope(&[b'x'; 4097], request),
            envelope(shell, &[])[..8].to_vec(),
        ] {
            assert!(read_request(&mut bad.as_slice(), true).is_err());
        }
        assert!(read_request(&mut envelope(&[b'x'; 4096], request).as_slice(), true).is_ok());
    }

    #[test]
    fn deferred_does_not_reframe_guest_content_or_later_requests() {
        let mut wire = DEFERRED_REQUEST.to_le_bytes().to_vec();
        send(&mut wire, b"slow").unwrap();
        send(&mut wire, &DEFERRED_REQUEST.to_le_bytes()).unwrap();
        assert!(read_request(&mut wire.as_slice(), false).is_err());
        let mut input = wire.as_slice();
        assert_eq!(
            read_request(&mut input, true).unwrap(),
            (b"slow".to_vec(), RequestMode::Deferred)
        );
        assert_eq!(
            read_request(&mut input, true).unwrap(),
            (DEFERRED_REQUEST.to_le_bytes().to_vec(), RequestMode::Normal)
        );
        assert!(input.is_empty());
        for size in [0, SHELL_REQUEST, DEFERRED_REQUEST, MAX_FRAME as u32 + 1] {
            let bytes = [DEFERRED_REQUEST.to_le_bytes(), size.to_le_bytes()].concat();
            assert!(read_request(&mut bytes.as_slice(), true).is_err());
        }
    }

    #[test]
    fn private_shiori_needs_matching_load_and_unload() {
        let store = Store::shiori("yaya.dll", &[]).unwrap();
        let plain = Store::legacy(false, vec![]);
        assert!(validate_state_exports(&plain, false, |_| false).is_ok());
        for (multi, load, unload) in [
            (false, "loadu", "unload"),
            (true, "multi_load", "multi_unload"),
        ] {
            assert!(validate_state_exports(&store, multi, |name| name != unload).is_err());
            assert!(validate_state_exports(&store, multi, |name| name == unload).is_err());
            assert!(
                validate_state_exports(&store, multi, |name| name == load || name == unload)
                    .is_ok()
            );
        }
    }

    #[test]
    fn incomplete_osv1_is_not_an_unchanged_acknowledgement() {
        let data = "satori_savedata.txt";
        let backup = "satori_savebackup.txt";
        let temp = "satori_savedata.tmp";
        let mut store = Store::shiori("satori.dll", &[]).unwrap();
        store.truncate(data);
        store.resize(data, 1).unwrap()[0] = 7;
        store.backup(data, backup, false).unwrap();
        let previous = store.snapshot();
        for mode in 0..8 {
            let mut files = Files::new(Store::shiori("satori.dll", &previous).unwrap());
            let store = &mut files.store;
            match mode {
                0 => {}
                1 => store.truncate(data),
                2 => store.truncate(temp),
                3 => store.rename(data, backup, true).unwrap(),
                4 => store.invalidate(),
                5 => {
                    store.resize(data, MAX_STATE - 1).unwrap();
                }
                6 => store.backup(data, backup, false).unwrap(),
                _ => store.delete(backup).unwrap(),
            }
            let mut out = vec![];
            finish_output(&mut out, &files, true, true).unwrap();
            if mode == 0 {
                assert_eq!(out, [0; 8]);
            } else {
                assert_eq!(out, 8u32.to_le_bytes());
            }
        }
        let mut files = Files::new(Store::shiori("satori.dll", &previous).unwrap());
        files.store.delete(backup).unwrap();
        files.store.resize(data, 1).unwrap()[0] = 8;
        let mut out = vec![];
        finish_output(&mut out, &files, true, true).unwrap();
        assert_eq!(&out[..4], &[0; 4]);
        let next = read_frame(&mut &out[4..], MAX_STATE).unwrap();
        let saved = Store::shiori("satori.dll", &next).unwrap();
        assert_eq!(saved.items[data], [8]);
        assert!(!saved.items.contains_key(backup));
        assert_eq!(
            Store::shiori("satori.dll", &previous).unwrap().items[data],
            [7]
        );
    }

    #[test]
    fn only_successful_load_and_unload_produce_a_shiori_frame() {
        let mut files = Files::new(Store::shiori("yaya.dll", &[]).unwrap());
        let mut out = Vec::new();
        finish_output(&mut out, &files, true, true).unwrap();
        assert_eq!(out, [0; 8]);
        files.store.truncate("yaya_variable.cfg");
        files.store.resize("yaya_variable.cfg", 1).unwrap()[0] = 9;
        for (ok, unloaded) in [(false, false), (true, false), (false, true)] {
            out.clear();
            finish_output(&mut out, &files, ok, unloaded).unwrap();
            assert_eq!(out, 8u32.to_le_bytes());
        }
        out.clear();
        finish_output(&mut out, &files, true, true).unwrap();
        assert_eq!(&out[..4], &[0; 4]);
        assert_eq!(
            read_frame(&mut &out[4..], MAX_STATE).unwrap(),
            files.snapshot()
        );
        out.clear();
        let shared = Files::new(Store::legacy(true, b"raw".to_vec()));
        finish_output(&mut out, &shared, true, false).unwrap();
        assert_eq!(out, b"\0\0\0\0\x03\0\0\0raw");
    }

    #[test]
    fn shiori_requires_dictionaries_before_vm_creation() {
        let mut header = b"ODL1".to_vec();
        header.push(6);
        header.extend_from_slice(&Sha256::digest([]));
        header.extend_from_slice(b"yaya.dll");
        let mut input = Vec::new();
        for frame in [&header[..], &[], &[], &[]] {
            send(&mut input, frame).unwrap();
        }
        let mut out = Vec::new();
        let error = run(&mut &input[..], &mut out).unwrap_err();
        assert_eq!(error.to_string(), "missing save dictionaries");
        assert!(out.is_empty());
    }
}
