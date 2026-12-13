//! One synthetic primary monitor, with no host windows, taskbar or device context.
use super::{encode, Vm, TEB};
use anyhow::{ensure, Result};

const PRIMARY: u64 = 0x10001;
const WIDTH: i32 = 1920;
const HEIGHT: i32 = 1080;
const CALLBACK_RECT: u64 = TEB + 0x2300;

fn bounds() -> [u8; 16] {
    let mut rect = [0; 16];
    rect[8..12].copy_from_slice(&WIDTH.to_le_bytes());
    rect[12..].copy_from_slice(&HEIGHT.to_le_bytes());
    rect
}

fn intersects(vm: &Vm, addr: u64) -> Result<bool> {
    let bytes = vm.read(addr, 16)?;
    let coordinate = |i: usize| i32::from_le_bytes(bytes[i..i + 4].try_into().unwrap());
    Ok(coordinate(0).max(0) < coordinate(8).min(WIDTH)
        && coordinate(4).max(0) < coordinate(12).min(HEIGHT))
}

fn enumerate(vm: &mut Vm, a: &[u64; 12]) -> Result<u64> {
    if a[0] != 0 || a[2] == 0 {
        vm.last_error = if a[0] != 0 { 6 } else { 87 };
        return Ok(0);
    }
    if a[1] != 0 && !intersects(vm, a[1])? {
        return Ok(1);
    }
    // With a NULL HDC the clip filters monitors, but MONITORENUMPROC
    // receives the full monitor rectangle in virtual-screen coordinates.
    ensure!(!vm.in_callback, "nested monitor callback");
    vm.write(CALLBACK_RECT, &bounds())?;
    vm.in_callback = true;
    let result = vm.nested_call(a[2], &[PRIMARY, 0, CALLBACK_RECT, a[3]]);
    vm.in_callback = false;
    Ok(u64::from(result? as u32 != 0))
}

fn info(vm: &mut Vm, monitor: u64, addr: u64, wide: bool) -> Result<u64> {
    if monitor != PRIMARY {
        vm.last_error = 1461; // ERROR_INVALID_MONITOR_HANDLE
        return Ok(0);
    }
    let size = if addr == 0 { 0 } else { vm.word(addr)? };
    if size != 40 && size != if wide { 104 } else { 72 } {
        vm.last_error = 87;
        return Ok(0);
    }
    let mut data = vec![0; size as usize];
    data[..4].copy_from_slice(&size.to_le_bytes());
    data[4..20].copy_from_slice(&bounds());
    data[20..36].copy_from_slice(&bounds());
    data[36] = 1; // MONITORINFOF_PRIMARY
    if size > 40 {
        let device = encode(r"\\.\DISPLAY1", wide);
        data[40..40 + device.len()].copy_from_slice(&device);
    }
    vm.write(addr, &data)?;
    Ok(1)
}

pub(super) fn invoke(vm: &mut Vm, name: &str, a: &[u64; 12]) -> Result<Option<(u64, usize)>> {
    let result = match name {
        "EnumDisplayMonitors" => (enumerate(vm, a)?, 4),
        "GetMonitorInfoA" | "GetMonitorInfoW" => (info(vm, a[0], a[1], name.ends_with('W'))?, 2),
        "EqualRect" => (u64::from(vm.read(a[0], 16)? == vm.read(a[1], 16)?), 2),
        "GetSystemMetrics" => (
            match a[0] as u32 {
                0 | 78 => WIDTH as u64,
                1 | 79 => HEIGHT as u64,
                76 | 77 => 0, // virtual origin
                80 | 81 => 1, // monitor count, same display format
                _ => return Ok(None),
            },
            1,
        ),
        _ => return Ok(None),
    };
    Ok(Some(result))
}
