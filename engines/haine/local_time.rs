// The event code reads these six fields of Win32 SYSTEMTIME.
#[allow(non_snake_case)]
pub(crate) struct LocalTime {
    pub wYear: u16,
    pub wMonth: u16,
    pub wDay: u16,
    pub wHour: u16,
    pub wMinute: u16,
    pub wSecond: u16,
}

pub(crate) fn get_local_time() -> LocalTime {
    let mut local = std::mem::MaybeUninit::uninit();
    let t = unsafe {
        let now = libc::time(std::ptr::null_mut());
        assert!(!libc::localtime_r(&now, local.as_mut_ptr()).is_null());
        local.assume_init()
    };
    LocalTime {
        wYear: (t.tm_year + 1900) as u16,
        wMonth: (t.tm_mon + 1) as u16,
        wDay: t.tm_mday as u16,
        wHour: t.tm_hour as u16,
        wMinute: t.tm_min as u16,
        wSecond: t.tm_sec as u16,
    }
}
