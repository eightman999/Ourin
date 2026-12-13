//! PE layout for the guest CPU. Never map a DLL into the host process.
//! Map the primary UKADOC module and explicitly supplied peers. No search
//! path, native symbol lookup, secondary executable or executable guest heap.
use crate::static_tls::{self, StaticTls};
use anyhow::{ensure, Context, Result};
use goblin::pe::{export::ExportAddressTableEntry, options::ParseOptions, PE};
use std::collections::HashMap;
use std::ops::Range;
use unicorn_engine::{Arch, Mode, Prot, Unicorn};

pub type Cpu = Unicorn<'static, ()>;
pub const RETURN: u64 = 0x6800_0000;
pub const PAGE: u64 = 4096;
const MAX_IMAGE: u64 = 128 * 1024 * 1024;
const MAX_IMPORTS: usize = 2048;
const CALL_STRIDE: u64 = 16;

pub struct Slot {
    pub address: u64,
    pub library: String,
    pub symbol: Symbol,
    pub delayed: bool,
}

pub enum Symbol {
    Module,
    Name(String),
    Ordinal(u16),
}

pub struct Image {
    pub pages: Vec<(Range<u64>, Prot)>,
    pub slots: Vec<Slot>,
    pub base: u64,
    pub is64: bool,
    pub entry: Option<u64>,
    pub resources: Option<Range<u64>>,
    pub exports: HashMap<String, u64>,
    pub ordinals: HashMap<u16, u64>,
    pub writable: Vec<Range<u64>>,
    pub executable: Vec<Range<u64>>,
    pub static_tls: Option<StaticTls>,
    imports: Vec<(String, String)>,
}

fn rounded(size: u64) -> u64 {
    (size + PAGE - 1) & !(PAGE - 1)
}

impl Image {
    pub fn parse(bytes: &[u8]) -> Result<PE<'_>> {
        ensure!(
            (0x40..=crate::MAX_DLL).contains(&bytes.len()),
            "invalid PE length"
        );
        let opts = ParseOptions {
            resolve_rva: true,
            parse_attribute_certificates: false,
        };
        static_tls::preflight(bytes, &opts).context("invalid PE or TLS header")?;
        PE::parse_with_opts(bytes, &opts).context("invalid PE")
    }

    pub fn cpu(is64: bool) -> Result<Cpu> {
        Ok(Cpu::new(
            Arch::X86,
            if is64 { Mode::MODE_64 } else { Mode::MODE_32 },
        )?)
    }

    pub fn map(
        cpu: &mut Cpu,
        pe: PE<'_>,
        bytes: &[u8],
        primary: bool,
        occupied: &mut Vec<Range<u64>>,
    ) -> Result<Self> {
        let header = pe
            .header
            .optional_header
            .context("missing optional header")?;
        let machine = pe.header.coff_header.machine;
        ensure!(
            pe.is_lib && matches!((machine, pe.is_64), (0x14c, false) | (0x8664, true)),
            "expected x86 or x64 DLL"
        );
        let directories = header.data_directories;
        ensure!(
            directories.get_clr_runtime_header().is_none(),
            "unsupported CLR"
        );
        let base = pe.image_base as u64;
        let size = u64::from(header.windows_fields.size_of_image);
        let headers = u64::from(header.windows_fields.size_of_headers);
        let ceiling = if pe.is_64 { 1u64 << 47 } else { 1u64 << 32 };
        ensure!(
            base >= 0x10000
                && base.is_multiple_of(PAGE)
                && (PAGE..=MAX_IMAGE).contains(&size)
                && base <= ceiling - rounded(size)
                && headers > 0
                && headers <= size
                && headers <= bytes.len() as u64,
            "invalid image range"
        );
        ensure!(
            (1..=96).contains(&pe.sections.len())
                && pe.imports.len() <= MAX_IMPORTS
                && pe.exports.len() <= 4096,
            "invalid PE table size"
        );

        let preferred = base;
        let fits = |base: u64| {
            occupied
                .iter()
                .all(|r| base + rounded(size) <= r.start || r.end <= base)
        };
        let base = if fits(preferred) {
            preferred
        } else {
            ensure!(
                !primary && pe.header.coff_header.characteristics & 1 == 0,
                "fixed image overlap"
            );
            // A position-independent DLL may have no address fixups at all.
            ensure!(
                directories.get_base_relocation_table().is_some()
                    || header.windows_fields.dll_characteristics & 0x40 != 0,
                "missing relocations"
            );
            (0x1000_0000..0xf000_0000u64)
                .step_by(0x10000)
                .find(|&candidate| fits(candidate))
                .context("guest address space exhausted")?
        };
        occupied.push(base..base + rounded(size));
        let mut image = Self {
            pages: vec![(base..base + rounded(headers), Prot::READ)],
            slots: Vec::new(),
            base,
            is64: pe.is_64,
            entry: None,
            exports: HashMap::new(),
            ordinals: HashMap::new(),
            imports: Vec::new(),
            writable: Vec::new(),
            executable: Vec::new(),
            static_tls: None,
            resources: None,
        };
        cpu.mem_map(base, rounded(headers), Prot::READ)?;
        cpu.mem_write(base, &bytes[..headers as usize])?;
        let mut executable = Vec::new();
        let mut sections = Vec::new();
        for s in &pe.sections {
            let start = u64::from(s.virtual_address);
            let length = u64::from(s.virtual_size.max(s.size_of_raw_data));
            if length == 0 {
                continue;
            }
            ensure!(
                start % PAGE == 0 && start + length <= size,
                "invalid section"
            );
            let raw = s.pointer_to_raw_data as usize;
            let count = s.size_of_raw_data as usize;
            let addr = base + start;
            let range = addr..addr + length;
            let code = s.characteristics & 0x2000_0000 != 0;
            let write = s.characteristics & 0x8000_0000 != 0;
            ensure!(!(code && write), "executable and writable section");
            let mut permissions = Prot::READ;
            if code {
                executable.push(range.clone());
                permissions |= Prot::EXEC;
            }
            if write {
                image.writable.push(range.clone());
                permissions |= Prot::WRITE;
            }
            sections.push(range);
            image
                .pages
                .push((addr..addr + rounded(length), permissions));
            cpu.mem_map(addr, rounded(length), permissions)
                .context("overlapping image sections")?;
            if count != 0 {
                let data = bytes.get(raw..raw + count).context("truncated section")?;
                cpu.mem_write(addr, data)?;
            }
        }
        if base != preferred {
            if let Some(reloc) = directories.get_base_relocation_table() {
                let start = base + u64::from(reloc.virtual_address);
                let end = start + u64::from(reloc.size);
                ensure!(
                    (8..=4 * 1024 * 1024).contains(&reloc.size)
                        && sections.iter().any(|s| s.contains(&start) && end <= s.end),
                    "invalid base relocation directory"
                );
                let data = cpu.mem_read_as_vec(start, reloc.size as usize)?;
                image.relocate(cpu, &sections, &data, preferred)?;
            }
        }
        if let Some(directory) = directories.get_resource_table() {
            let start = base + u64::from(directory.virtual_address);
            let end = start + u64::from(directory.size);
            ensure!(
                start < end && sections.iter().any(|s| s.contains(&start) && end <= s.end),
                "invalid resource table"
            );
            image.resources = Some(start..end);
        }
        let code_at = |rva: usize| -> Result<u64> {
            let addr = base
                .checked_add(rva as u64)
                .context("invalid code offset")?;
            ensure!(
                executable.iter().any(|r| r.contains(&addr)),
                "non-code export or entry"
            );
            Ok(addr)
        };
        if pe.entry != 0 {
            image.entry = Some(code_at(pe.entry)?);
        }
        // The address table includes exports without names. Its indexes are
        // relative to OrdinalBase, not to the first name in the name table.
        // Only peer code is callable this way. Primary UKADOC entry points
        // must still be explicitly named.
        if let (false, Some(table)) = (primary, &pe.export_data) {
            let header = &table.export_directory_table;
            ensure!(
                header.address_table_entries <= 4096
                    && header.address_table_entries as usize == table.export_address_table.len(),
                "invalid dependency export table"
            );
            for (i, entry) in table.export_address_table.iter().enumerate() {
                let ExportAddressTableEntry::ExportRVA(rva) = entry else {
                    anyhow::bail!("forwarded dependency export");
                };
                if *rva == 0 {
                    continue;
                }
                let ordinal = header
                    .ordinal_base
                    .checked_add(i as u32)
                    .and_then(|n| u16::try_from(n).ok())
                    .context("invalid dependency ordinal")?;
                if ordinal != 0 {
                    image.ordinals.insert(ordinal, code_at(*rva as usize)?);
                }
            }
        }
        for export in pe.exports {
            let Some(name) = export.name else { continue };
            if primary
                && !matches!(
                    name,
                    "request"
                        | "load"
                        | "loadu"
                        | "unload"
                        | "multi_request"
                        | "multi_load"
                        | "multi_loadu"
                        | "multi_unload"
                )
            {
                continue;
            }
            ensure!(
                (1..=256).contains(&name.len())
                    && export.reexport.is_none()
                    && image
                        .exports
                        .insert(name.to_owned(), code_at(export.rva)?)
                        .is_none(),
                "invalid export"
            );
        }
        ensure!(
            !primary
                || image.exports.contains_key("request")
                || (image.exports.contains_key("multi_request")
                    && image.exports.contains_key("multi_unload")
                    && (image.exports.contains_key("multi_load")
                        || image.exports.contains_key("multi_loadu"))),
            "not a UKADOC module"
        );

        // Leave the IAT unbound until all approved peers have been validated.
        let width = if pe.is_64 { 8 } else { 4 };
        let mut slots = std::collections::BTreeSet::new();
        for import in pe.imports {
            let at = base + import.offset as u64;
            ensure!(
                sections
                    .iter()
                    .any(|s| s.contains(&at) && at + width <= s.end)
                    && !executable.iter().any(|s| s.contains(&at))
                    && slots.range((at - width + 1)..(at + width)).next().is_none(),
                "invalid import slot"
            );
            ensure!(
                (1..=256).contains(&import.name.len()) && (1..=128).contains(&import.dll.len()),
                "unsupported or invalid imported name"
            );
            // goblin reports a zero hint/name RVA only for ordinal imports.
            let symbol = if import.rva == 0 {
                ensure!(import.ordinal != 0, "invalid ordinal import");
                Symbol::Ordinal(import.ordinal)
            } else {
                Symbol::Name(import.name.into_owned())
            };
            slots.insert(at);
            image.slots.push(Slot {
                address: at,
                library: import.dll.to_ascii_lowercase(),
                symbol,
                delayed: false,
            });
        }
        image.executable = executable;
        if let Some(dir) = directories.get_delay_import_descriptor() {
            image.delay_imports(cpu, dir, &pe.sections, bytes, slots)?;
        }
        if let Some(dir) = directories.get_tls_table() {
            let tls = StaticTls::read(&image, cpu, dir, &sections, &image.executable, occupied)?;
            image.writable.push(tls.storage.clone());
            image.static_tls = Some(tls);
        }
        Ok(image)
    }

    // Resolve before any guest code. Do not call a delay helper or
    // support old VA descriptors, cached bindings, or explicit unload.
    // https://learn.microsoft.com/windows/win32/debug/pe-format#the-delay-load-directory-table
    fn delay_imports(
        &mut self,
        cpu: &Cpu,
        dir: &goblin::pe::data_directories::DataDirectory,
        sections: &[goblin::pe::section_table::SectionTable],
        bytes: &[u8],
        mut slots: std::collections::BTreeSet<u64>,
    ) -> Result<()> {
        let base = self.base;
        let width = if self.is64 { 8 } else { 4 };
        let size = dir.size as usize;
        ensure!(
            (64..=65 * 32).contains(&size)
                && size.is_multiple_of(32)
                && dir.virtual_address.is_multiple_of(4),
            "invalid delay directory"
        );
        // Metadata must be file-backed read-only data in this image. Each
        // table, including its terminator, must fit in one section.
        let data = |rva: u32| -> Result<&[u8]> {
            for section in sections {
                let Some(offset) = rva.checked_sub(section.virtual_address) else {
                    continue;
                };
                if offset < section.size_of_raw_data {
                    ensure!(
                        section.characteristics & 0xe000_0000 == 0x4000_0000,
                        "invalid delay metadata"
                    );
                    let raw = section.pointer_to_raw_data as usize;
                    return bytes
                        .get(raw + offset as usize..raw + section.size_of_raw_data as usize)
                        .context("truncated delay metadata");
                }
            }
            anyhow::bail!("invalid delay RVA")
        };
        let text = |rva, skip: usize, limit: usize| -> Result<String> {
            let raw = data(rva)?.get(skip..).context("invalid delay name")?;
            let end = raw
                .iter()
                .take(limit + 1)
                .position(|&b| b == 0)
                .context("unterminated delay name")?;
            ensure!(
                end > 0 && raw[..end].iter().all(u8::is_ascii_graphic),
                "invalid delay name"
            );
            Ok(std::str::from_utf8(&raw[..end])?.to_owned())
        };
        let word = |buf: &[u8]| -> u64 {
            let mut little = [0; 8];
            little[..buf.len()].copy_from_slice(buf);
            u64::from_le_bytes(little)
        };
        let mut reserve = |at: u64| -> Result<()> {
            ensure!(
                at.is_multiple_of(width)
                    && slots.range((at - width + 1)..(at + width)).next().is_none(),
                "overlapping delay slots"
            );
            slots.insert(at);
            Ok(())
        };
        let table = data(dir.virtual_address)?
            .get(..size)
            .context("truncated delay directory")?;
        ensure!(
            table[size - 32..].iter().all(|&v| v == 0),
            "unterminated delay directory"
        );
        let mut count = self.slots.len();
        let flag = 1u64 << (width * 8 - 1);
        for row in table[..size - 32].chunks_exact(32) {
            let field = |i: usize| word(&row[i * 4..i * 4 + 4]) as u32;
            ensure!(
                field(0) == 1 && row[20..].iter().all(|&v| v == 0),
                "unsupported delay attributes or bindings"
            );
            let library = text(field(1), 0, 128)?.to_ascii_lowercase();
            let handle = base + u64::from(field(2));
            let iat = base + u64::from(field(3));
            let writable = |at| {
                self.writable
                    .iter()
                    .any(|s| s.contains(&at) && at + width <= s.end)
            };
            ensure!(
                writable(handle)
                    && writable(iat)
                    && word(&cpu.mem_read_as_vec(handle, width as usize)?) == 0,
                "invalid delay storage"
            );
            reserve(handle)?;
            self.slots.push(Slot {
                address: handle,
                library: library.clone(),
                symbol: Symbol::Module,
                delayed: true,
            });
            ensure!(
                u64::from(field(4)).is_multiple_of(width),
                "unaligned delay import table"
            );
            let names = data(field(4))?;
            let mut entries = names.chunks_exact(width as usize);
            let end = self
                .writable
                .iter()
                .find(|s| s.contains(&iat))
                .context("invalid delay IAT")?
                .end;
            let mut at = iat;
            loop {
                let value = word(entries.next().context("truncated delay INT")?);
                ensure!(at + width <= end, "truncated delay IAT");
                reserve(at)?;
                let initial = word(&cpu.mem_read_as_vec(at, width as usize)?);
                if value == 0 {
                    ensure!(iat != at && initial == 0, "invalid delay terminator");
                    break;
                }
                count += 1;
                ensure!(
                    count <= MAX_IMPORTS && self.executable.iter().any(|s| s.contains(&initial)),
                    "invalid delay thunk or import limit"
                );
                let symbol = if value & flag != 0 {
                    let ordinal = u16::try_from(value ^ flag)?;
                    ensure!(ordinal != 0, "invalid delay ordinal");
                    Symbol::Ordinal(ordinal)
                } else {
                    Symbol::Name(text(u32::try_from(value)?, 2, 256)?)
                };
                self.slots.push(Slot {
                    address: at,
                    library: library.clone(),
                    symbol,
                    delayed: true,
                });
                at += width;
            }
        }
        Ok(())
    }

    // PE/COFF .reloc blocks use a page RVA plus 12-bit offsets. Every write
    // must land in this image, even though the CPU can see other DLLs.
    fn relocate(
        &self,
        cpu: &mut Cpu,
        sections: &[Range<u64>],
        mut data: &[u8],
        preferred: u64,
    ) -> Result<()> {
        let delta = self.base.wrapping_sub(preferred);
        let width = if self.is64 { 8 } else { 4 };
        let mut seen = std::collections::BTreeSet::new();
        while !data.is_empty() {
            ensure!(data.len() >= 8, "truncated relocation block");
            let page = u32::from_le_bytes(data[..4].try_into()?) as u64;
            let len = u32::from_le_bytes(data[4..8].try_into()?) as usize;
            ensure!(
                page.is_multiple_of(PAGE)
                    && (8..=data.len()).contains(&len)
                    && len.is_multiple_of(4),
                "invalid relocation block"
            );
            for pair in data[8..len].chunks_exact(2) {
                let value = u16::from_le_bytes([pair[0], pair[1]]);
                let kind = value >> 12;
                if kind == 0 {
                    continue;
                }
                ensure!(
                    kind == if self.is64 { 10 } else { 3 },
                    "unsupported relocation"
                );
                let at = self.base + page + u64::from(value & 0xfff);
                ensure!(
                    sections
                        .iter()
                        .any(|r| r.contains(&at) && at + width <= r.end)
                        && seen.len() < 262144
                        && seen.range((at - width + 1)..(at + width)).next().is_none(),
                    "invalid relocation target"
                );
                seen.insert(at);
                let mut bytes = [0; 8];
                cpu.mem_read(at, &mut bytes[..width as usize])?;
                let adjusted = u64::from_le_bytes(bytes).wrapping_add(delta);
                cpu.mem_write(at, &adjusted.to_le_bytes()[..width as usize])?;
            }
            data = &data[len..];
        }
        Ok(())
    }

    pub fn gate(&mut self, library: String, name: String) -> u64 {
        let gate = if library == "kernel32.dll"
            && matches!(
                name.as_str(),
                "EnterCriticalSection" | "LeaveCriticalSection"
            ) {
            RETURN - PAGE
        } else {
            RETURN + CALL_STRIDE * (self.imports.len() as u64 + 1)
        };
        self.imports.push((library, name));
        gate
    }

    pub fn hook(&self, cpu: &mut Cpu) -> Result<()> {
        // A single threaded guest cannot block on itself in Win32's
        // recursive critical sections. For these void calls only, let the
        // guest CPU return directly. Its stack convention is stdcall on
        // x86 (RET 4), caller cleanup on x64 (RET). This page is never
        // executable on the host, and never writable by the guest.
        let leave = RETURN - PAGE;
        cpu.mem_map(leave, PAGE, Prot::EXEC | Prot::READ)?;
        cpu.mem_write(leave, if self.is64 { &[0xc3] } else { &[0xc2, 4, 0] })?;
        // One bounded hook covers all import stops. An exit list makes
        // Unicorn invalidate each import's translation on every API call.
        let gates = rounded(CALL_STRIDE * (self.imports.len() as u64 + 1));
        cpu.mem_map(RETURN, gates, Prot::EXEC | Prot::READ)?;
        cpu.add_code_hook(RETURN, RETURN + gates - 1, |uc, _, _| {
            if uc.emu_stop().is_err() {
                std::process::exit(13);
            }
        })?;
        Ok(())
    }

    pub fn api(&self, pc: u64) -> Option<&(String, String)> {
        let offset = pc.checked_sub(RETURN + CALL_STRIDE)?;
        if offset % CALL_STRIDE != 0 {
            return None;
        }
        self.imports.get((offset / CALL_STRIDE) as usize)
    }

    pub fn kernel_import(&self, name: &str) -> Option<u64> {
        self.imports
            .iter()
            .position(|(library, symbol)| library == "kernel32.dll" && symbol == name)
            .map(|index| RETURN + (index as u64 + 1) * CALL_STRIDE)
    }
}
