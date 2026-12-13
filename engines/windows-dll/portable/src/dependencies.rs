//! Explicit, per-session PE dependencies. Validate and link the complete set
//! before running guest code. Never consult a host loader or filesystem.
use crate::image::{Cpu, Image, Slot, Symbol, PAGE, RETURN};
use crate::vm::{Vm, DLL_DIR, TLS_VECTOR};
use anyhow::{ensure, Context, Result};
use std::collections::{HashMap, HashSet};
use std::ops::Range;

const MIB: usize = 1024 * 1024;
pub const KERNEL: u64 = 0x6f00_0000;

fn system(name: &str) -> bool {
    matches!(
        name,
        "kernel32.dll"
            | "kernelbase.dll"
            | "ntdll.dll"
            | "user32.dll"
            | "gdi32.dll"
            | "advapi32.dll"
            | "shell32.dll"
            | "shlwapi.dll"
            | "msvcrt.dll"
            | "ucrtbase.dll"
            | "mscoree.dll"
            | "ole32.dll"
            | "oleaut32.dll"
            | "comdlg32.dll"
            | "comctl32.dll"
            | "ws2_32.dll"
            | "wininet.dll"
            | "winmm.dll"
            | "version.dll"
            | "crypt32.dll"
            | "imm32.dll"
    ) || name.starts_with("api-ms-")
        || name.starts_with("ext-ms-")
}

fn basename(name: &str) -> bool {
    (5..=128).contains(&name.len())
        && name.ends_with(".dll")
        && !name.starts_with('.')
        && !name.contains("..")
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}

// Names in the manifest are canonical, relative and ASCII. Never normalize
// the approval itself. The guest may use Win32 path separators at runtime.
pub(crate) fn valid(name: &str) -> bool {
    let mut parts = name.rsplit('/');
    let file = parts.next().unwrap_or_default();
    name.len() <= 128
        && basename(file)
        && !system(file)
        && parts.all(|part| {
            !part.is_empty()
                && !part.starts_with('.')
                && !part.ends_with('.')
                && !part.contains("..")
                && part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        })
}

fn dynamic_key(input: &str) -> Option<String> {
    if !input.is_ascii() || input.ends_with(['/', '\\']) {
        return None;
    }
    let mut key = crate::catalog::key(input, false)?;
    if !input.contains(['.', '/', '\\']) {
        key.push_str(".dll");
    }
    valid(&key).then_some(key)
}

struct Library {
    name: String,
    image: Image,
    pages: Vec<Vec<u8>>,
    children: Vec<usize>,
    references: usize,
    dynamic: usize,
}

#[derive(Default)]
pub struct Dependencies {
    libraries: Vec<Library>,
    roots: Vec<usize>,
    order: Vec<usize>,
    // DllMain may query existing modules but must not re-enter this loader.
    busy: bool,
}

impl Dependencies {
    pub(crate) fn is_empty(&self) -> bool {
        self.libraries.is_empty()
    }

    pub fn prepare(
        bytes: &[u8],
        file: &str,
        sources: &[(String, Vec<u8>)],
        mut occupied: Vec<Range<u64>>,
    ) -> Result<(Image, Cpu, Self)> {
        ensure!(sources.len() <= 8, "dependency count limit");
        let mut total = 0;
        let mut names = HashMap::new();
        let mut basenames = HashSet::from([file.to_ascii_lowercase()]);
        for (id, (name, data)) in sources.iter().enumerate() {
            let key = name.to_ascii_lowercase();
            let leaf = key.rsplit('/').next().unwrap_or_default();
            ensure!(
                valid(&key) && basenames.insert(leaf.to_owned()),
                "invalid or duplicate dependency name"
            );
            names.insert(key, id);
            ensure!(data.len() <= 32 * MIB, "dependency size limit");
            total += data.len();
            ensure!(total <= 64 * MIB, "dependency total size limit");
        }
        // In the original mode Unicorn checks the exact mapped pages. Only
        // reserve the full possible gate range when allocating peers.
        if sources.is_empty() {
            occupied.clear();
        } else {
            occupied.extend([RETURN - PAGE..RETURN + 0x50000, KERNEL..KERNEL + PAGE]);
        }
        let pe = Image::parse(bytes)?;
        let mut cpu = Image::cpu(pe.is_64)?;
        let mut main = Image::map(&mut cpu, pe, bytes, true, &mut occupied)?;
        let mut deps = Self::default();
        let mut mapped = 0u64;
        for (name, data) in sources {
            let pe = Image::parse(data)?;
            ensure!(pe.is_64 == main.is64, "dependency architecture mismatch");
            mapped += u64::from(
                pe.header
                    .optional_header
                    .context("invalid PE header")?
                    .windows_fields
                    .size_of_image,
            );
            ensure!(mapped <= 128 * MIB as u64, "dependency mapped size limit");
            let image = Image::map(&mut cpu, pe, data, false, &mut occupied)?;
            deps.libraries.push(Library {
                name: name.clone(),
                image,
                pages: vec![],
                children: vec![],
                references: 0,
                dynamic: 0,
            });
        }

        let slots = std::mem::take(&mut main.slots);
        deps.roots = deps.link(&mut cpu, &mut main, &names, slots, None)?;
        for i in 0..deps.libraries.len() {
            let slots = std::mem::take(&mut deps.libraries[i].image.slots);
            let directory = deps.libraries[i]
                .name
                .rsplit_once('/')
                .map(|(dir, _)| dir.to_ascii_lowercase());
            deps.libraries[i].children =
                deps.link(&mut cpu, &mut main, &names, slots, directory.as_deref())?;
        }
        for i in 0..deps.libraries.len() {
            deps.check_cycle(i, 0)?;
        }
        // Keep the pristine, linked pages for LoadLibrary. Unloaded DLLs
        // must not remain executable via stale handles or function pointers.
        for lib in &mut deps.libraries {
            for (page, _) in &lib.image.pages {
                let size = page.end - page.start;
                let data = cpu.mem_read_as_vec(page.start, size as usize)?;
                lib.pages.push(data);
                cpu.mem_unmap(page.start, size)?;
            }
        }
        main.hook(&mut cpu)?;
        Ok((main, cpu, deps))
    }

    fn link(
        &self,
        cpu: &mut Cpu,
        main: &mut Image,
        names: &HashMap<String, usize>,
        slots: Vec<Slot>,
        directory: Option<&str>,
    ) -> Result<Vec<usize>> {
        let mut children = vec![];
        for slot in slots {
            // A library in a subfolder can import an explicitly listed sibling.
            // Never search other folders for a matching basename.
            let key = slot.library.replace('\\', "/");
            let peer = directory
                .filter(|_| basename(&key))
                .and_then(|dir| names.get(&format!("{dir}/{key}")))
                .or_else(|| names.get(&key));
            let target = if let Some(&index) = peer {
                if !children.contains(&index) {
                    children.push(index);
                }
                let image = &self.libraries[index].image;
                match &slot.symbol {
                    Symbol::Module => Some(&image.base),
                    Symbol::Name(name) => image.exports.get(name),
                    Symbol::Ordinal(value) => image.ordinals.get(value),
                }
                .copied()
                .context("missing dependency export")?
            } else if slot.delayed {
                // No dormant unknown gates for delay imports. Only this
                // kernel subset has a virtual module handle and a known ABI.
                ensure!(key == "kernel32.dll", "unapproved delayed library");
                match slot.symbol {
                    Symbol::Module => KERNEL,
                    Symbol::Name(name)
                        if matches!(
                            name.as_str(),
                            "GetLastError"
                                | "SetLastError"
                                | "GetCurrentThreadId"
                                | "GetCurrentProcessId"
                                | "GetTickCount"
                                | "QueryPerformanceCounter"
                                | "QueryPerformanceFrequency"
                                | "GlobalAlloc"
                                | "GlobalFree"
                                | "GlobalSize"
                                | "GlobalReAlloc"
                                | "GlobalLock"
                                | "GlobalUnlock"
                                | "LocalAlloc"
                                | "LocalFree"
                                | "LocalSize"
                                | "LocalReAlloc"
                                | "LocalLock"
                                | "LocalUnlock"
                        ) || (main.is64 && name == "GetTickCount64") =>
                    {
                        main.gate(key, name)
                    }
                    _ => anyhow::bail!("unsupported delayed API"),
                }
            } else {
                // Preserve the legacy behavior for unused non-system imports
                // when there is no external library capability at all.
                ensure!(
                    names.is_empty() || (basename(&slot.library) && system(&slot.library)),
                    "unapproved static import"
                );
                let Symbol::Name(name) = slot.symbol else {
                    anyhow::bail!("ordinal requires an approved dependency");
                };
                main.gate(slot.library, name)
            };
            cpu.mem_write(
                slot.address,
                &target.to_le_bytes()[..if main.is64 { 8 } else { 4 }],
            )?;
        }
        Ok(children)
    }

    fn check_cycle(&self, i: usize, seen: u16) -> Result<()> {
        ensure!(seen & (1 << i) == 0, "cyclic DLL imports");
        for &child in &self.libraries[i].children {
            self.check_cycle(child, seen | (1 << i))?;
        }
        Ok(())
    }

    pub fn writable(&self, addr: u64, size: u64) -> bool {
        self.libraries.iter().any(|lib| {
            lib.references != 0
                && lib
                    .image
                    .writable
                    .iter()
                    .any(|r| r.contains(&addr) && size <= r.end - addr)
        })
    }

    fn by_base(&self, base: u64) -> Option<usize> {
        self.libraries
            .iter()
            .position(|lib| lib.references > 0 && lib.image.base == base)
    }

    pub fn loaded(&self, base: u64) -> bool {
        self.by_base(base).is_some()
    }

    pub(crate) fn active(&self) -> impl Iterator<Item = &Image> {
        self.libraries
            .iter()
            .filter(|lib| lib.references != 0)
            .map(|lib| &lib.image)
    }

    pub fn filename(&self, base: u64) -> Option<String> {
        let lib = &self.libraries[self.by_base(base)?];
        Some(format!("{DLL_DIR}{}", lib.name.replace('/', "\\")))
    }

    pub fn ordinal(&self, base: u64, ordinal: u16) -> Option<u64> {
        self.libraries[self.by_base(base)?]
            .image
            .ordinals
            .get(&ordinal)
            .copied()
    }

    pub fn export(&self, base: u64, name: &str) -> Option<u64> {
        self.libraries[self.by_base(base)?]
            .image
            .exports
            .get(name)
            .copied()
    }
}

impl Vm {
    pub fn attach_dependencies(&mut self) -> Result<()> {
        self.deps.busy = true;
        for index in self.deps.roots.clone() {
            if !self.acquire(index, false)? {
                self.detach_dependencies()?;
                anyhow::bail!("dependency initialization rejected");
            }
        }
        self.deps.busy = false;
        Ok(())
    }

    pub fn detach_dependencies(&mut self) -> Result<()> {
        self.deps.busy = true;
        while let Some(&i) = self.deps.order.last() {
            self.deps.libraries[i].references = 1;
            self.release(i, false)?;
        }
        self.deps.busy = false;
        Ok(())
    }

    fn acquire(&mut self, i: usize, nested: bool) -> Result<bool> {
        if self.deps.libraries[i].references > 0 {
            self.deps.libraries[i].references += 1;
            return Ok(true);
        }
        let children = self.deps.libraries[i].children.clone();
        for (n, &child) in children.iter().enumerate() {
            if !self.acquire(child, nested)? {
                for &previous in children[..n].iter().rev() {
                    self.release(previous, nested)?;
                }
                return Ok(false);
            }
        }
        let lib = &mut self.deps.libraries[i];
        for ((page, prot), data) in lib.image.pages.iter().zip(&lib.pages) {
            self.cpu.mem_map(page.start, page.end - page.start, *prot)?;
            self.cpu.mem_write(page.start, data)?;
        }
        lib.references = 1;
        self.deps.order.push(i);
        if !self.module_entry(Some(i), true, nested)? {
            self.release(i, nested)?;
            return Ok(false);
        }
        Ok(true)
    }

    fn release(&mut self, i: usize, nested: bool) -> Result<()> {
        if self.deps.libraries[i].references > 1 {
            self.deps.libraries[i].references -= 1;
            return Ok(());
        }
        self.module_entry(Some(i), false, nested)?;
        let lib = &mut self.deps.libraries[i];
        lib.references = 0;
        self.deps.order.retain(|&index| index != i);
        for (page, _) in &lib.image.pages {
            self.cpu.mem_unmap(page.start, page.end - page.start)?;
        }
        for child in lib.children.clone().into_iter().rev() {
            self.release(child, nested)?;
        }
        Ok(())
    }

    // Slot zero belongs to the primary module. Dependency slots are stable
    // over repeated LoadLibrary/FreeLibrary calls, independent of load order.
    pub(crate) fn module_entry(
        &mut self,
        peer: Option<usize>,
        attach: bool,
        nested: bool,
    ) -> Result<bool> {
        let (image, slot) = match peer {
            Some(i) => (&self.deps.libraries[i].image, (i + 1) as u32),
            None => (&self.image, 0),
        };
        let args = [image.base, u64::from(attach), 0];
        let entry = image.entry;
        let vector = TLS_VECTOR + u64::from(slot) * if image.is64 { 8 } else { 4 };
        let (storage, callbacks) = if let Some(tls) = &image.static_tls {
            if attach {
                tls.install(&mut self.cpu, slot)?;
            }
            (Some(tls.storage.clone()), tls.callbacks.clone())
        } else {
            (None, vec![])
        };
        if let Some(range) = &storage {
            if attach {
                self.write_ptr(vector, range.start)?;
            }
        }
        let mut call = |address| {
            if nested {
                self.nested_call(address, &args)
            } else {
                self.call(address, &args)
            }
        };
        if attach {
            for callback in callbacks {
                call(callback)?;
            }
            return match entry {
                Some(address) => Ok(call(address)? as u32 != 0),
                None => Ok(true),
            };
        }
        if let Some(address) = entry {
            call(address)?;
        }
        for callback in callbacks {
            call(callback)?;
        }
        if let Some(range) = storage {
            self.write_ptr(vector, 0)?;
            self.cpu.mem_unmap(range.start, range.end - range.start)?;
        }
        Ok(true)
    }

    pub fn library(&mut self, input: &str, load: bool) -> Result<u64> {
        let Some(key) = dynamic_key(input) else {
            self.last_error = 126;
            return Ok(0);
        };
        let Some(i) = self
            .deps
            .libraries
            .iter()
            .position(|lib| lib.name.eq_ignore_ascii_case(&key))
        else {
            self.last_error = 126;
            return Ok(0);
        };
        if load {
            if self.deps.busy {
                self.last_error = 1114;
                return Ok(0);
            }
            self.deps.busy = true;
            let success = self.acquire(i, true)?;
            self.deps.busy = false;
            if !success {
                self.last_error = 1114;
                return Ok(0);
            }
            self.deps.libraries[i].dynamic += 1;
        }
        let lib = &self.deps.libraries[i];
        if lib.references == 0 {
            self.last_error = 126;
            return Ok(0);
        }
        Ok(lib.image.base)
    }

    pub fn free_library(&mut self, base: u64) -> Result<u64> {
        let Some(i) = self.deps.by_base(base) else {
            self.last_error = 6;
            return Ok(0);
        };
        if self.deps.busy || self.deps.libraries[i].dynamic == 0 {
            self.last_error = 6;
            return Ok(0);
        }
        self.deps.busy = true;
        self.deps.libraries[i].dynamic -= 1;
        self.release(i, true)?;
        self.deps.busy = false;
        Ok(1)
    }
}
