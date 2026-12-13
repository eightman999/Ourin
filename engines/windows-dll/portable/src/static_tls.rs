//! Static thread-local storage for the single emulated Windows thread.
//! TlsAlloc uses a separate Win32 slot namespace. No host TLS, loader or
//! callback address is exposed to the module.
use crate::image::{Cpu, Image, PAGE};
use anyhow::{ensure, Context, Result};
use goblin::pe::{
    data_directories::DataDirectory, header, options::ParseOptions, tls::ImageTlsDirectory, utils,
};
use std::ops::Range;
use unicorn_engine::Prot;

const MAX_DATA: u64 = 1024 * 1024;
const MAX_CALLBACKS: usize = 32;

pub struct StaticTls {
    pub callbacks: Vec<u64>,
    pub storage: Range<u64>,
    initial: Vec<u8>,
    index: u64,
}

// Bound the raw slice and null-terminated callback walk before goblin
// materializes TlsData. The relocated guest view is checked separately.
pub fn preflight(bytes: &[u8], opts: &ParseOptions) -> Result<()> {
    let h = header::Header::parse(bytes)?;
    let opt = h.optional_header.context("missing PE optional header")?;
    let Some(dir) = opt.data_directories.get_tls_table() else {
        return Ok(());
    };
    ensure!(
        opt.data_directories.get_clr_runtime_header().is_none(),
        "native TLS on a managed DLL"
    );
    let mut pos = h.dos_header.pe_pointer as usize
        + header::SIZEOF_PE_MAGIC
        + header::SIZEOF_COFF_HEADER
        + h.coff_header.size_of_optional_header as usize;
    let sections = h.coff_header.sections(bytes, &mut pos)?;
    let align = opt.windows_fields.file_alignment;
    let wide = opt.standard_fields.magic == 0x20b;
    ensure!(
        dir.size == if wide { 40 } else { 24 } && dir.virtual_address != 0,
        "invalid TLS directory size"
    );
    let raw = if wide {
        ImageTlsDirectory::parse_with_opts::<u64>(bytes, *dir, &sections, align, opts)?
    } else {
        ImageTlsDirectory::parse_with_opts::<u32>(bytes, *dir, &sections, align, opts)?
    };
    let offset = |address: u64| -> Result<usize> {
        let rva = address
            .checked_sub(opt.windows_fields.image_base)
            .context("TLS address below image")?;
        ensure!(
            rva < u64::from(opt.windows_fields.size_of_image),
            "TLS address outside image"
        );
        utils::find_offset(rva as usize, &sections, align, opts).context("invalid TLS data RVA")
    };
    let start = raw.start_address_of_raw_data;
    let size = data_size(start, raw.end_address_of_raw_data, raw.size_of_zero_fill)?;
    if start != 0 {
        let at = offset(start)?;
        ensure!(
            at <= bytes.len() && size as usize <= bytes.len() - at,
            "truncated TLS data"
        );
    }
    if raw.address_of_callbacks != 0 {
        let at = offset(raw.address_of_callbacks)?;
        let width = if wide { 8 } else { 4 };
        ensure!(
            bytes
                .get(at..)
                .context("TLS array outside file")?
                .chunks_exact(width)
                .take(MAX_CALLBACKS + 1)
                .any(|p| p.iter().all(|v| *v == 0)),
            "unterminated TLS callback list"
        );
    }
    Ok(())
}

fn data_size(start: u64, end: u64, zero: u32) -> Result<u64> {
    let size = end.checked_sub(start).context("inverted TLS bounds")?;
    ensure!(
        (start != 0 || end == 0) && size <= MAX_DATA && u64::from(zero) <= MAX_DATA - size,
        "TLS template exceeds limit"
    );
    Ok(size)
}

fn within(ranges: &[Range<u64>], at: u64, size: u64) -> bool {
    ranges.iter().any(|r| r.contains(&at) && size <= r.end - at)
}

impl StaticTls {
    // PE directory fields contain absolute guest addresses, including the
    // callback table entries. Check the values *after* any base relocation.
    pub fn read(
        image: &Image,
        cpu: &Cpu,
        dir: &DataDirectory,
        sections: &[Range<u64>],
        code: &[Range<u64>],
        occupied: &mut Vec<Range<u64>>,
    ) -> Result<Self> {
        let width = if image.is64 { 8 } else { 4 };
        let addr = image.base + u64::from(dir.virtual_address);
        ensure!(
            within(sections, addr, u64::from(dir.size)) && u64::from(dir.size) == width * 4 + 8,
            "invalid TLS directory"
        );
        let ptr = |address: u64| -> Result<u64> {
            let mut raw = [0; 8];
            cpu.mem_read(address, &mut raw[..width as usize])?;
            Ok(u64::from_le_bytes(raw))
        };
        let start = ptr(addr)?;
        let end = ptr(addr + width)?;
        let index = ptr(addr + 2 * width)?;
        let array = ptr(addr + 3 * width)?;
        let mut fields = [0; 8];
        cpu.mem_read(addr + 4 * width, &mut fields)?;
        let zero = u32::from_le_bytes(fields[..4].try_into()?);
        let flags = u32::from_le_bytes(fields[4..].try_into()?);
        ensure!(
            flags & !0xf00000 == 0 && flags <= 0xe00000,
            "invalid TLS alignment"
        );
        let size = data_size(start, end, zero)?;
        ensure!(
            start == 0 || within(sections, start, size),
            "TLS template outside module"
        );
        ensure!(
            within(&image.writable, index, 4)
                && !image
                    .slots
                    .iter()
                    .any(|slot| index < slot.address + width && slot.address < index + 4),
            "invalid TLS index"
        );
        let mut callbacks = Vec::new();
        if array != 0 {
            for i in 0..=MAX_CALLBACKS {
                ensure!(
                    within(sections, array, width * (i as u64 + 1)),
                    "TLS array outside module"
                );
                let callback = ptr(array + i as u64 * width)?;
                if callback == 0 {
                    break;
                }
                ensure!(
                    i < MAX_CALLBACKS && within(code, callback, 1),
                    "invalid TLS callback"
                );
                callbacks.push(callback);
            }
        }
        let initial = if size == 0 {
            Vec::new()
        } else {
            cpu.mem_read_as_vec(start, size as usize)?
        };
        // Use a dedicated, non-executable guest mapping. An address supplied
        // by the DLL cannot choose the destination or alias a heap block.
        let total = (size + u64::from(zero)).max(1).next_multiple_of(PAGE);
        let at = (0x7100_0000..0x7e00_0000u64)
            .step_by(65536)
            .find(|&at| {
                occupied
                    .iter()
                    .all(|r| at + total <= r.start || r.end <= at)
            })
            .context("no address for guest TLS")?;
        let storage = at..at + total;
        occupied.push(storage.clone());
        Ok(Self {
            callbacks,
            storage,
            initial,
            index,
        })
    }

    pub fn install(&self, cpu: &mut Cpu, slot: u32) -> Result<()> {
        // Fresh mappings are zeroed. Re-loading a DLL must never inherit its
        // previous thread-local values, even if given the same slot.
        cpu.mem_map(
            self.storage.start,
            self.storage.end - self.storage.start,
            Prot::READ | Prot::WRITE,
        )?;
        if !self.initial.is_empty() {
            cpu.mem_write(self.storage.start, &self.initial)?;
        }
        cpu.mem_write(self.index, &slot.to_le_bytes())?;
        Ok(())
    }
}
