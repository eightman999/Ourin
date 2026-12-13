//! Win32 services implemented in a single guest thread. No host handles,
//! environment, registry, UI, networking or native library loading here.
use crate::dependencies::KERNEL;
use crate::vm::{encode, Vm, DLL_DIR, INVALID32};
use anyhow::{bail, ensure, Result};
use time::{OffsetDateTime, UtcOffset};

const FILETIME_EPOCH: i128 = 116_444_736_000_000_000;
const JST_TICKS: u64 = 9 * 60 * 60 * 10_000_000;

fn time_bytes(now: OffsetDateTime) -> Vec<u8> {
    [
        now.year() as u16,
        now.month() as u16,
        now.weekday().number_days_from_sunday() as u16,
        now.day() as u16,
        now.hour() as u16,
        now.minute() as u16,
        now.second() as u16,
        now.millisecond(),
    ]
    .into_iter()
    .flat_map(u16::to_le_bytes)
    .collect()
}

fn output_string(
    vm: &mut Vm,
    address: u64,
    capacity: u64,
    s: &str,
    wide: bool,
) -> Result<(u64, bool)> {
    let mut data = encode(s, wide);
    let unit = if wide { 2 } else { 1 };
    let n = (data.len() / unit) as u64;
    if capacity <= n {
        vm.last_error = 122;
        return Ok((n + 1, false));
    }
    data.resize(data.len() + unit, 0);
    vm.write(address, &data)?;
    Ok((n, true))
}

pub fn invoke(vm: &mut Vm, name: &str, a: &[u64; 12]) -> Result<(u64, usize)> {
    if let Some(result) = crate::gui::invoke(vm, name, a)? {
        return Ok(result);
    }
    if let Some(result) = crate::nls::dispatch(vm, name, a)? {
        return Ok(result);
    }
    if let Some(result) = crate::vm::events::invoke(vm, name, a)? {
        return Ok(result);
    }
    if let Some(result) = crate::files::invoke(vm, name, a)? {
        return Ok(result);
    }
    if let Some(result) = crate::resources::invoke(vm, name, a)? {
        return Ok(result);
    }
    let wide = name.ends_with('W');
    let (x, y, z) = (a[0], a[1], a[2]);
    let ans = match name {
        "AreFileApisANSI" => (1, 0),
        // This guest has no host window handles or file mappings.
        "OpenFileMappingA" | "OpenFileMappingW" => {
            vm.last_error = 2;
            (0, 3)
        }
        "GlobalAlloc" | "LocalAlloc" => {
            ensure!(x & 2 == 0, "movable memory is unsupported");
            (vm.alloc(y, x & 0x40 != 0)?, 2)
        }
        "GlobalSize" | "LocalSize" => (vm.heap.size(x).unwrap_or(0), 1),
        "GlobalFree" | "LocalFree" => (if x == 0 || vm.heap.release(x) { 0 } else { x }, 1),
        "GlobalReAlloc" | "LocalReAlloc" => (vm.realloc(x, y, z & 0x40 != 0)?, 3),
        "GlobalLock" | "LocalLock" => (if vm.heap.size(x).is_some() { x } else { 0 }, 1),
        "GlobalUnlock" | "LocalUnlock" => {
            vm.last_error = 0;
            (0, 1)
        }
        "HeapCreate" => (2, 3),
        "HeapDestroy" => (u64::from(x == 2), 1),
        "GetProcessHeap" => (1, 0),
        "HeapAlloc" => (vm.alloc(z, y & 8 != 0)?, 3),
        "HeapReAlloc" => (vm.realloc(z, a[3], y & 8 != 0)?, 4),
        "HeapSize" => (vm.heap.size(z).unwrap_or(vm.invalid()), 3),
        "HeapFree" => (u64::from(z == 0 || vm.heap.release(z)), 3),
        "VirtualAlloc" => {
            // No executable mappings. Older static CRTs reserve and then
            // commit a subrange of the same block.
            if !matches!(a[3], 1 | 2 | 4) || y == 0 || y > crate::heap::SIZE {
                vm.last_error = 87;
                (0, 4)
            } else if x == 0 {
                (vm.alloc((y + 4095) & !4095, true)?, 4)
            } else if z == 0x1000 && vm.writable(x, y) {
                (x, 4)
            } else {
                vm.last_error = 487;
                (0, 4)
            }
        }
        "VirtualFree" => (
            u64::from(match z {
                0x8000 => y == 0 && vm.heap.release(x),
                0x4000 => vm.writable(x, y),
                _ => false,
            }),
            3,
        ),
        "IsBadWritePtr" => (u64::from(!vm.writable(x, y)), 2),
        "IsBadReadPtr" => (u64::from(vm.read(x, y as usize).is_err()), 2),
        "GetLastError" => (u64::from(vm.last_error), 0),
        "EnumSystemLocalesA" | "EnumSystemLocalesW" => {
            if x == 0 {
                vm.last_error = 87;
                (0, 2)
            } else if y as u32 > 2 {
                vm.last_error = 1004;
                (0, 2)
            } else {
                vm.enum_locales(x, wide)?;
                (1, 2)
            }
        }
        "SetLastError" => {
            vm.last_error = x as u32;
            (0, 1)
        }
        "GetCurrentThreadId" | "GetCurrentProcessId" => (1, 0),
        "GetSystemInfo" | "GetNativeSystemInfo" => {
            // A single virtual CPU. Do not disclose any host configuration.
            let x64 = vm.image.is64;
            let width = if x64 { 8 } else { 4 };
            let mut data = Vec::with_capacity(24 + 3 * width);
            data.extend_from_slice(&(if x64 { 9u32 } else { 0 }).to_le_bytes());
            data.extend_from_slice(&4096u32.to_le_bytes());
            for value in [
                0x10000u64,
                if x64 { 0x7fff_fffe_ffff } else { 0x7ffe_ffff },
                1,
            ] {
                data.extend_from_slice(&value.to_le_bytes()[..width]);
            }
            for value in [1u32, if x64 { 8664 } else { 586 }, 65536, 6] {
                data.extend_from_slice(&value.to_le_bytes());
            }
            vm.write(x, &data)?;
            (0, 1)
        }
        "GetCurrentProcess" => (vm.invalid(), 0),
        "GetCurrentThread" => (vm.invalid() - 1, 0),
        // Only store the guest address. A fault always ends this VM. The
        // host never installs a handler or resumes from a guest fault.
        "SetUnhandledExceptionFilter" => (std::mem::replace(&mut vm.exception_filter, x), 1),
        // Allow runtimes to detect that vectored handlers are unavailable.
        // Never tell the guest a handler was installed. CPU faults still end the VM.
        "AddVectoredExceptionHandler" | "RemoveVectoredExceptionHandler" => {
            vm.last_error = 120; // ERROR_CALL_NOT_IMPLEMENTED
            (0, if name.starts_with("Add") { 2 } else { 1 })
        }
        "DisableThreadLibraryCalls" => (u64::from(x == vm.image.base || vm.deps.loaded(x)), 1),
        "FreeLibrary" => (if x == KERNEL { 1 } else { vm.free_library(x)? }, 1),
        "TlsAlloc" => {
            let idx = (0..1088u32).find(|i| !vm.tls.contains_key(i));
            if let Some(i) = idx {
                vm.tls.insert(i, 0);
            }
            (idx.map(u64::from).unwrap_or(INVALID32), 0)
        }
        "TlsGetValue" => {
            let result = vm.tls.get(&(x as u32)).copied();
            vm.last_error = if result.is_some() { 0 } else { 87 };
            (result.unwrap_or(0), 1)
        }
        "TlsSetValue" => {
            if let Some(slot) = vm.tls.get_mut(&(x as u32)) {
                *slot = y;
                (1, 2)
            } else {
                vm.last_error = 87;
                (0, 2)
            }
        }
        "TlsFree" => (u64::from(vm.tls.remove(&(x as u32)).is_some()), 1),
        // With one guest thread there is no contention or blocking.
        "InitializeCriticalSection"
        | "EnterCriticalSection"
        | "LeaveCriticalSection"
        | "DeleteCriticalSection" => (0, 1),
        "InitializeCriticalSectionAndSpinCount" => (1, 2),
        "InterlockedExchange" => {
            let before = vm.word(x)?;
            vm.write_u32(x, y as u32)?;
            (u64::from(before), 2)
        }
        "InterlockedIncrement" | "InterlockedDecrement" => {
            let before = vm.word(x)?;
            let next = if name == "InterlockedIncrement" {
                before.wrapping_add(1)
            } else {
                before.wrapping_sub(1)
            };
            vm.write_u32(x, next)?;
            (u64::from(next), 1)
        }
        "GetVersion" => (0x1db1_0106, 0),
        "GetVersionExA" | "GetVersionExW" => {
            let size = vm.word(x)?;
            if matches!(size, 148 | 156 | 276 | 284) {
                vm.write(x + 4, &vec![0; size as usize - 4])?;
                for (i, v) in [6, 1, 7601, 2].iter().enumerate() {
                    vm.write_u32(x + 4 + i as u64 * 4, *v)?;
                }
                (1, 1)
            } else {
                vm.last_error = 87;
                (0, 1)
            }
        }
        "GetSystemTime" | "GetLocalTime" => {
            let mut now = OffsetDateTime::now_utc();
            if name == "GetLocalTime" {
                now = now.to_offset(UtcOffset::from_hms(9, 0, 0).unwrap());
            }
            vm.write(x, &time_bytes(now))?;
            (0, 1)
        }
        "FileTimeToLocalFileTime" | "LocalFileTimeToFileTime" | "FileTimeToSystemTime" => {
            let ticks = u64::from_le_bytes(vm.read(x, 8)?.try_into().unwrap());
            let result = match name {
                "FileTimeToSystemTime" => OffsetDateTime::from_unix_timestamp_nanos(
                    (i128::from(ticks) - FILETIME_EPOCH) * 100,
                )
                .ok()
                .map(time_bytes),
                _ => {
                    let adjusted = if name == "FileTimeToLocalFileTime" {
                        ticks.checked_add(JST_TICKS)
                    } else {
                        ticks.checked_sub(JST_TICKS)
                    };
                    adjusted
                        .filter(|&n| n <= i64::MAX as u64)
                        .map(|n| n.to_le_bytes().to_vec())
                }
            };
            if let Some(bytes) = result {
                vm.write(y, &bytes)?;
                (1, 2)
            } else {
                vm.last_error = 87;
                (0, 2)
            }
        }
        "GetTimeZoneInformation" => {
            vm.write(x, &[0; 172])?;
            vm.write_u32(x, -540i32 as u32)?;
            vm.write(x + 4, &encode("Tokyo Standard Time", true))?;
            (0, 1)
        }
        "GetSystemTimeAsFileTime" => {
            let ticks = OffsetDateTime::now_utc().unix_timestamp_nanos() / 100 + FILETIME_EPOCH;
            vm.write(x, &(ticks as u64).to_le_bytes())?;
            (0, 1)
        }
        "GetTickCount" => (vm.launched.elapsed().as_millis() as u32 as u64, 0),
        "GetTickCount64" if vm.image.is64 => (vm.launched.elapsed().as_millis() as u64, 0),
        "QueryPerformanceCounter" | "QueryPerformanceFrequency" => {
            let n = if name == "QueryPerformanceFrequency" {
                1_000_000
            } else {
                vm.launched.elapsed().as_micros() as u64
            };
            vm.write(x, &n.to_le_bytes())?;
            (1, 1)
        }
        "Sleep" if x <= 100 => {
            std::thread::sleep(std::time::Duration::from_millis(x));
            (0, 1)
        }
        "GetCommandLineA" | "GetCommandLineW" => (vm.command_line(wide), 0),
        "GetEnvironmentStrings" | "GetEnvironmentStringsA" | "GetEnvironmentStringsW" => {
            (vm.alloc(4, true)?, 0)
        }
        "FreeEnvironmentStringsA" | "FreeEnvironmentStringsW" => (u64::from(vm.heap.release(x)), 1),
        "GetEnvironmentVariableA" | "GetEnvironmentVariableW" => {
            vm.last_error = 203;
            (0, 3)
        }
        "ExpandEnvironmentStringsW" | "ExpandEnvironmentStringsA" => {
            let value = vm.string(x, wide)?;
            let (count, copied) = output_string(vm, y, z, &value, wide)?;
            (count + u64::from(copied), 3)
        }
        "GetModuleHandleA" | "GetModuleHandleW" | "LoadLibraryA" | "LoadLibraryW"
        | "LoadLibraryExA" | "LoadLibraryExW" => {
            let extended = name.starts_with("LoadLibraryEx");
            let argc = if extended { 3 } else { 1 };
            let flags = if extended { z as u32 } else { 0 };
            if x == 0 && name.starts_with("GetModule") {
                (vm.image.base, 1)
            } else if x == 0 || (extended && y != 0) || !matches!(flags, 0 | 8) {
                vm.last_error = 87;
                (0, argc)
            } else {
                let dll = vm.string(x, wide)?.to_ascii_lowercase();
                // LOAD_WITH_ALTERED_SEARCH_PATH requires an absolute path.
                // Only the virtual module directory and its approved files
                // exist here. Sibling imports were bound before guest entry.
                if flags == 8
                    && !dll
                        .replace('/', "\\")
                        .starts_with(&DLL_DIR.to_ascii_lowercase())
                {
                    vm.last_error = 87;
                    (0, argc)
                } else if matches!(dll.as_str(), "kernel32" | "kernel32.dll" | "kernelbase.dll") {
                    (KERNEL, argc)
                } else {
                    (vm.library(&dll, name.starts_with("Load"))?, argc)
                }
            }
        }
        "GetProcAddress" => {
            let addr = if y <= 0xffff {
                vm.deps.ordinal(x, y as u16)
            } else if x == KERNEL || vm.deps.loaded(x) {
                let symbol = vm.string(y, false)?;
                if x == KERNEL {
                    vm.image.kernel_import(&symbol)
                } else {
                    vm.deps.export(x, &symbol)
                }
            } else {
                None
            };
            if addr.is_none() {
                vm.last_error = 127;
            }
            (addr.unwrap_or(0), 2)
        }
        "GetModuleFileNameA" | "GetModuleFileNameW" => {
            let file = if x == 0 {
                "C:\\Ourin\\ourin.exe".to_owned()
            } else if x == vm.image.base {
                vm.filename.clone()
            } else if let Some(path) = vm.deps.filename(x) {
                path
            } else {
                vm.last_error = 6;
                return Ok((0, 3));
            };
            let (n, ok) = output_string(vm, y, z, &file, wide)?;
            (if ok { n } else { 0 }, 3)
        }
        "GetFullPathNameA" | "GetFullPathNameW" => {
            let Some(path) = crate::catalog::full_path(&vm.string(x, wide)?) else {
                vm.last_error = 123;
                return Ok((0, 4));
            };
            let (count, copied) = output_string(vm, z, y as u32 as u64, &path, wide)?;
            if copied && a[3] != 0 {
                let offset = path.rfind('\\').map_or(0, |i| i + 1);
                let leaf = if offset == path.len() {
                    0
                } else {
                    z + encode(&path[..offset], wide).len() as u64
                };
                vm.write_ptr(a[3], leaf)?;
            }
            (count, 4)
        }
        "GetCurrentDirectoryW" | "GetCurrentDirectoryA" => (
            output_string(vm, y, x, DLL_DIR.trim_end_matches('\\'), wide)?.0,
            2,
        ),
        "GetStartupInfoA" | "GetStartupInfoW" => {
            let n = if vm.image.is64 { 104 } else { 68 };
            vm.write(x, &vec![0; n])?;
            vm.write_u32(x, n as u32)?;
            (0, 1)
        }
        "GetStdHandle" => (0, 1), // the guest does not inherit the framing pipes
        "AllocConsole" | "FreeConsole" => {
            vm.last_error = if name == "AllocConsole" { 5 } else { 6 };
            (0, 0) // no terminal and no access to the host's standard streams
        }
        "SetStdHandle" => {
            vm.last_error = 5;
            (0, 2)
        }
        "SetHandleCount" => (x, 1),
        "ExitProcess" | "TerminateProcess" => bail!("guest exited"),
        _ => {
            let label: String = name
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
                .take(64)
                .collect();
            bail!("unsupported Win32 API: {label}")
        }
    };
    Ok(ans)
}
