//! Events and semaphores exist only inside one single-threaded guest. No host handles,
//! inter-process namespaces, timers or worker threads.
use super::{Vm, INVALID32};
use anyhow::Result;
use std::{cell::Cell, collections::BTreeMap, rc::Rc};

// Separate from the file (0x1000) and search (0x2000) handle ranges.
const HANDLES: std::ops::Range<u64> = 0x3000..0x3040;
const THREADS: std::ops::Range<u64> = 0x3100..0x3140;
const WAIT_TIMEOUT: u64 = 258;
const ERROR_INVALID_HANDLE: u32 = 6;
const ERROR_NOT_SUPPORTED: u32 = 50;

struct Event {
    name: Option<String>,
    manual: bool,
    semaphore_limit: Option<i32>,
    count: Cell<i32>,
}

#[derive(Default)]
pub(crate) struct Events {
    handles: BTreeMap<u64, Rc<Event>>,
    // Guest-local references to the one existing thread. No thread creation,
    // foreign handles, handle inheritance or duplication of file handles.
    threads: std::collections::BTreeSet<u64>,
}

impl Events {
    fn create(
        &mut self,
        name: Option<String>,
        manual: bool,
        initial: i32,
        semaphore_limit: Option<i32>,
    ) -> (u64, u32) {
        let mut available = HANDLES;
        let Some(handle) = available.find(|h| !self.handles.contains_key(h)) else {
            return (0, 4); // ERROR_TOO_MANY_OPEN_FILES
        };
        let existing = name.as_ref().and_then(|key| {
            self.handles
                .values()
                .find(|e| e.name.as_ref() == Some(key))
                .cloned()
        });
        let (event, error) = match existing {
            Some(event) if event.semaphore_limit.is_some() != semaphore_limit.is_some() => {
                return (0, ERROR_INVALID_HANDLE)
            }
            Some(event) => (event, 183), // ERROR_ALREADY_EXISTS: ignore both flags
            None => (
                Rc::new(Event {
                    name,
                    manual,
                    semaphore_limit,
                    count: Cell::new(initial),
                }),
                0,
            ),
        };
        self.handles.insert(handle, event);
        (handle, error)
    }
}

pub(crate) fn invoke(vm: &mut Vm, name: &str, a: &[u64; 12]) -> Result<Option<(u64, usize)>> {
    let handle = a[0];
    let result = match name {
        "DuplicateHandle" => {
            let mut available = THREADS;
            if handle != vm.invalid()
                || a[2] != vm.invalid()
                || a[3] == 0
                || a[5] as u32 != 0
                || a[6] as u32 != 2
                || (a[1] != vm.invalid() - 1 && !vm.events.threads.contains(&a[1]))
            {
                vm.last_error = ERROR_NOT_SUPPORTED;
                (0, 7)
            } else if let Some(free) = available.find(|h| !vm.events.threads.contains(h)) {
                vm.write_ptr(a[3], free)?;
                vm.events.threads.insert(free);
                (1, 7)
            } else {
                vm.last_error = 4;
                (0, 7)
            }
        }
        "GetHandleInformation" => {
            if vm.events.threads.contains(&handle) || vm.events.handles.contains_key(&handle) {
                vm.write_u32(a[1], 0)?;
                (1, 2)
            } else {
                vm.last_error = ERROR_INVALID_HANDLE;
                (0, 2)
            }
        }
        "GetThreadPriority" => {
            if handle == vm.invalid() - 1 || vm.events.threads.contains(&handle) {
                (0, 1) // THREAD_PRIORITY_NORMAL
            } else {
                vm.last_error = ERROR_INVALID_HANDLE;
                (0x7fff_ffff, 1)
            }
        }
        "CloseHandle" if THREADS.contains(&handle) => {
            if vm.events.threads.remove(&handle) {
                (1, 1)
            } else {
                vm.last_error = ERROR_INVALID_HANDLE;
                (0, 1)
            }
        }
        "CreateEventA" | "CreateEventW" | "CreateSemaphoreA" | "CreateSemaphoreW" => {
            if a[0] != 0 {
                // A security descriptor or inheritance policy cannot be honored.
                vm.last_error = ERROR_NOT_SUPPORTED;
                return Ok(Some((0, 4)));
            }
            let key = if a[3] == 0 {
                None
            } else {
                let raw = vm.string(a[3], name.ends_with('W'))?;
                let local = raw.strip_prefix("Local\\").unwrap_or(&raw);
                if raw.encode_utf16().count() > 260
                    || local.contains('\\')
                    || (local.is_empty() && !raw.is_empty())
                {
                    vm.last_error = 123; // ERROR_INVALID_NAME
                    return Ok(Some((0, 4)));
                }
                (!local.is_empty()).then(|| local.to_owned())
            };
            let (id, error) = if name.starts_with("CreateSemaphore") {
                let (initial, maximum) = (a[1] as i32, a[2] as i32);
                if initial < 0 || maximum <= 0 || initial > maximum {
                    (0, 87)
                } else {
                    vm.events.create(key, false, initial, Some(maximum))
                }
            } else {
                vm.events
                    .create(key, a[1] as u32 != 0, i32::from(a[2] as u32 != 0), None)
            };
            vm.last_error = error;
            (id, 4)
        }
        "SetEvent" | "ResetEvent" => {
            if let Some(event) = vm
                .events
                .handles
                .get(&handle)
                .filter(|v| v.semaphore_limit.is_none())
            {
                event.count.set(i32::from(name == "SetEvent"));
                (1, 1)
            } else {
                vm.last_error = ERROR_INVALID_HANDLE;
                (0, 1)
            }
        }
        "ReleaseSemaphore" => {
            let Some((event, maximum)) = vm
                .events
                .handles
                .get(&handle)
                .and_then(|v| Some((v.clone(), v.semaphore_limit?)))
            else {
                vm.last_error = ERROR_INVALID_HANDLE;
                return Ok(Some((0, 3)));
            };
            let add = a[1] as i32;
            let old = event.count.get();
            if add <= 0 || add > maximum - old {
                vm.last_error = if add <= 0 { 87 } else { 298 };
                (0, 3)
            } else {
                if a[2] != 0 {
                    vm.write_u32(a[2], old as u32)?;
                }
                event.count.set(old + add);
                (1, 3)
            }
        }
        "WaitForSingleObject" | "WaitForSingleObjectEx" => {
            let extended = name.ends_with("Ex");
            if extended && a[2] as u32 != 0 {
                vm.last_error = ERROR_NOT_SUPPORTED;
                return Ok(Some((INVALID32, 3)));
            }
            let status = match vm.events.handles.get(&handle) {
                Some(event) if event.count.get() > 0 => {
                    if !event.manual {
                        event.count.set(event.count.get() - 1);
                    }
                    0 // WAIT_OBJECT_0
                }
                // No second guest thread can signal a pending event. Resolve
                // finite timeouts immediately and refuse a permanent deadlock.
                Some(_) if a[1] as u32 != u32::MAX => WAIT_TIMEOUT,
                Some(_) => {
                    vm.last_error = ERROR_NOT_SUPPORTED;
                    INVALID32
                }
                None => {
                    vm.last_error = ERROR_INVALID_HANDLE;
                    INVALID32
                }
            };
            (status, if extended { 3 } else { 2 })
        }
        "CloseHandle" if HANDLES.contains(&handle) => {
            if vm.events.handles.remove(&handle).is_some() {
                (1, 1)
            } else {
                vm.last_error = ERROR_INVALID_HANDLE;
                (0, 1)
            }
        }
        _ => return Ok(None),
    };
    Ok(Some(result))
}
