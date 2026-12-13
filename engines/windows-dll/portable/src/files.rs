//! Virtual files. This module receives bytes only. A DLL-supplied path is
//! never passed to the host OS. Only private state and a scoped shell descriptor are writable.
mod ranges;
use crate::catalog::{key, Catalog, Info, MAX_SHELL, SHELL};
use crate::saves::{Store, MAX_STATE};
use crate::vm::{Vm, INVALID32};
use anyhow::{ensure, Result};
use std::collections::BTreeMap;

const HANDLE: u64 = 0x1000;
// Never reuse an expired scratch handle for a save or a later notification.
const SHELL_HANDLES: std::ops::Range<u64> = 0x1000_0000..0x2000_0000;
const ACCESS_DENIED: u32 = 5;
const NOT_FOUND: u32 = 2;
const MOVEFILE_REPLACE_EXISTING: u32 = 1;

struct OpenFile {
    key: String,
    position: usize,
    read: bool,
    write: bool,
    share: u32,
}

pub struct Files {
    pub store: Store,
    locks: ranges::Locks,
    handles: BTreeMap<u64, OpenFile>,
    finds: BTreeMap<u64, std::vec::IntoIter<Info>>,
    pub catalog: Catalog,
    shell_handles: std::ops::Range<u64>,
}

impl Files {
    pub fn new(store: Store) -> Self {
        Self {
            store,
            locks: ranges::Locks::default(),
            handles: BTreeMap::new(),
            finds: BTreeMap::new(),
            catalog: Catalog::default(),
            shell_handles: SHELL_HANDLES,
        }
    }

    pub fn finish_shell(&mut self) -> Vec<u8> {
        let Some(shell) = self.catalog.shell.take() else {
            return vec![];
        };
        let before = self.handles.len();
        self.handles.retain(|h, _| !SHELL_HANDLES.contains(h));
        if shell.failed || self.handles.len() != before {
            vec![]
        } else {
            shell.bytes
        }
    }

    fn bytes(&self, id: &str) -> Option<&[u8]> {
        self.store
            .items
            .get(id)
            .map(Vec::as_slice)
            .or_else(|| self.catalog.get(id))
    }

    fn resize(&mut self, handle: u64, len: usize) -> Result<&mut Vec<u8>, u32> {
        let file = self.handles.get(&handle).ok_or(6u32)?;
        if !file.write {
            return Err(ACCESS_DENIED);
        }
        if file.key == SHELL {
            self.catalog.shell.as_mut().ok_or(6u32)?.resize(len)
        } else {
            self.store.resize(&file.key, len)
        }
    }

    fn open_state_file(&self) -> bool {
        self.handles
            .values()
            .any(|file| self.store.allows(&file.key))
    }

    // A guest can ignore a failed write and still return success from unload.
    // File-open and rotation probes (e.g. absent first backup) are recoverable.
    fn record_io_failure(&mut self, operation: &str, handle: u64) {
        if SHELL_HANDLES.contains(&handle) {
            if matches!(
                operation,
                "WriteFile" | "SetEndOfFile" | "FlushFileBuffers" | "SetFilePointer"
            ) {
                if let Some(shell) = self.catalog.shell.as_mut() {
                    shell.failed = true;
                }
            }
            return;
        }
        if self.store.is_shiori()
            && matches!(operation, "WriteFile" | "SetEndOfFile" | "FlushFileBuffers")
        {
            self.store.invalidate();
        }
    }

    pub fn pending_snapshot(&self) -> bool {
        self.store.database_dirty()
            || self.store.shiori_pending()
            || (self.store.is_shiori() && self.open_state_file())
    }

    pub fn snapshot(&self) -> Vec<u8> {
        if self.open_state_file() {
            return Vec::new();
        }
        self.store.snapshot()
    }

    fn closed_key(&self, path: &str) -> Result<String, u32> {
        let id = key(path, false).ok_or(ACCESS_DENIED)?;
        if self.handles.values().any(|file| file.key == id) {
            return Err(32);
        }
        Ok(id)
    }

    fn backup(&mut self, from: &str, to: &str, fail_if_exists: bool) -> Result<(), u32> {
        let from = self.closed_key(from)?;
        let to = self.closed_key(to)?;
        self.store.backup(&from, &to, fail_if_exists)
    }

    fn rotate(&mut self, from: &str, to: Option<&str>, flags: u32) -> Result<(), u32> {
        // Only synchronous same-store moves. A NULL destination is reserved
        // for DeleteFile; never interpret MoveFileEx as a deferred deletion.
        if flags & !MOVEFILE_REPLACE_EXISTING != 0 || (to.is_none() && flags != 0) {
            return Err(87);
        }
        let from = self.closed_key(from)?;
        let to = to.map(|path| self.closed_key(path)).transpose()?;
        match to {
            Some(to) => self
                .store
                .rename(&from, &to, flags == MOVEFILE_REPLACE_EXISTING),
            None => self.store.delete(&from),
        }
    }

    fn open(&mut self, path: &str, access: u32, share: u32, mode: u32) -> Result<(u64, u32), u32> {
        let id = key(path, false).ok_or(NOT_FOUND)?;
        let scratch = id == SHELL && self.catalog.shell.is_some();
        let changeable = scratch || self.store.allows(&id);
        let read = access & 0x9000_0001 != 0;
        let write = access & 0x5000_0006 != 0;
        let existed = self.bytes(&id).is_some();
        if !changeable && !existed {
            return Err(NOT_FOUND);
        }
        if !changeable && (write || !matches!(mode, 3 | 4)) {
            return Err(ACCESS_DENIED);
        }
        if !(1..=5).contains(&mode) {
            return Err(87);
        }
        if mode == 1 && existed {
            return Err(80);
        }
        if matches!(mode, 3 | 5) && !existed {
            return Err(NOT_FOUND);
        }
        if (matches!(mode, 1 | 2 | 5) || !existed) && !write {
            return Err(ACCESS_DENIED);
        }
        for file in self.handles.values().filter(|f| f.key == id) {
            if (file.read && share & 1 == 0)
                || (file.write && share & 2 == 0)
                || (read && file.share & 1 == 0)
                || (write && file.share & 2 == 0)
            {
                return Err(32);
            }
        }
        if self.handles.len() >= 64 {
            return Err(4);
        }
        let handle = if scratch {
            self.shell_handles.next()
        } else {
            (HANDLE..HANDLE + 64).find(|id| !self.handles.contains_key(id))
        }
        .ok_or(4u32)?;
        if !existed || matches!(mode, 2 | 5) {
            if scratch {
                self.catalog.shell.as_mut().unwrap().bytes.clear();
            } else {
                self.store.truncate(&id);
            }
        }
        self.handles.insert(
            handle,
            OpenFile {
                key: id,
                position: 0,
                read,
                write,
                share,
            },
        );
        Ok((
            handle,
            if existed && matches!(mode, 2 | 4) {
                183
            } else {
                0
            },
        ))
    }
}

pub fn invoke(vm: &mut Vm, name: &str, a: &[u64; 12]) -> Result<Option<(u64, usize)>> {
    let handle = a[0];
    macro_rules! fail {
        ($err:expr, $result:expr, $argc:expr) => {{
            vm.files.record_io_failure(name, handle);
            vm.last_error = $err;
            return Ok(Some(($result, $argc)));
        }};
    }
    let ans = match name {
        "GetFileAttributesA"
        | "GetFileAttributesW"
        | "GetFileAttributesExA"
        | "GetFileAttributesExW" => {
            let extended = name.contains("Ex");
            let path = vm.string(handle, name.ends_with('W'))?;
            let info = key(&path, false).and_then(|k| vm.files.catalog.info(&k, &vm.files.store));
            let Some(info) = info else {
                if extended {
                    fail!(NOT_FOUND, 0, 3);
                }
                fail!(NOT_FOUND, INVALID32, 1);
            };
            if extended {
                if a[1] != 0 {
                    fail!(87, 0, 3);
                }
                vm.write(a[2], &info.attributes())?;
                (1, 3)
            } else {
                (info.attr as u64, 1)
            }
        }
        "FindFirstFileA" | "FindFirstFileW" => {
            let wide = name.ends_with('W');
            let Some(pattern) = key(&vm.string(handle, wide)?, true) else {
                fail!(NOT_FOUND, vm.invalid(), 2);
            };
            let Some(id) = (0x2000..0x2020).find(|id| !vm.files.finds.contains_key(id)) else {
                fail!(4, vm.invalid(), 2);
            };
            let mut entries = vm.files.catalog.find(&pattern, &vm.files.store).into_iter();
            let Some(bytes) = entries.find_map(|i| i.find_data(wide)) else {
                fail!(NOT_FOUND, vm.invalid(), 2);
            };
            vm.write(a[1], &bytes)?;
            vm.files.finds.insert(id, entries);
            (id, 2)
        }
        "FindNextFileA" | "FindNextFileW" => {
            let Some(entries) = vm.files.finds.get_mut(&handle) else {
                fail!(6, 0, 2);
            };
            let Some(bytes) = entries.find_map(|i| i.find_data(name.ends_with('W'))) else {
                fail!(18, 0, 2);
            };
            vm.write(a[1], &bytes)?;
            (1, 2)
        }
        "FindClose" => {
            if vm.files.finds.remove(&handle).is_none() {
                fail!(6, 0, 1);
            }
            (1, 1)
        }
        "DeleteFileA" | "DeleteFileW" | "MoveFileA" | "MoveFileW" | "MoveFileExA"
        | "MoveFileExW" => {
            let argc = if name.starts_with("MoveFileEx") {
                3
            } else if name.starts_with("Move") {
                2
            } else {
                1
            };
            if !(vm.files.store.is_shiori() || (argc == 1 && vm.files.store.is_database())) {
                fail!(ACCESS_DENIED, 0, argc);
            }
            if handle == 0 || (argc >= 2 && a[1] == 0) {
                fail!(87, 0, argc);
            }
            let wide = name.ends_with('W');
            let from = vm.string(handle, wide)?;
            let to = if argc >= 2 {
                Some(vm.string(a[1], wide)?)
            } else {
                None
            };
            let flags = if argc == 3 { a[2] as u32 } else { 0 };
            if let Err(code) = vm.files.rotate(&from, to.as_deref(), flags) {
                fail!(code, 0, argc);
            }
            (1, argc)
        }
        "RemoveDirectoryA" | "RemoveDirectoryW" => fail!(ACCESS_DENIED, 0, 1),
        "SetFileAttributesA" | "SetFileAttributesW" | "CreateDirectoryA" | "CreateDirectoryW" => {
            fail!(ACCESS_DENIED, 0, 2)
        }
        "CopyFileA" | "CopyFileW" => {
            if !vm.files.store.is_shiori() {
                fail!(ACCESS_DENIED, 0, 3);
            }
            if handle == 0 || a[1] == 0 {
                fail!(87, 0, 3);
            }
            let wide = name.ends_with('W');
            let from = vm.string(handle, wide)?;
            let to = vm.string(a[1], wide)?;
            if let Err(code) = vm.files.backup(&from, &to, a[2] as u32 != 0) {
                fail!(code, 0, 3);
            }
            (1, 3)
        }
        "CreateFileW" | "CreateFileA" => {
            let path = vm.string(handle, name.ends_with('W'))?;
            if vm.files.store.is_database() && a[5] & 0x4000_0000 != 0 {
                fail!(50, vm.invalid(), 7); // asynchronous handles are unavailable
            }
            match vm.files.open(&path, a[1] as u32, a[2] as u32, a[4] as u32) {
                Ok((h, e)) => {
                    vm.last_error = e;
                    (h, 7)
                }
                Err(e) => fail!(e, vm.invalid(), 7),
            }
        }
        "CloseHandle" => {
            if vm.files.handles.remove(&handle).is_none() {
                fail!(6, 0, 1);
            }
            vm.files.locks.close(handle);
            (1, 1)
        }
        "LockFile" | "UnlockFile" | "LockFileEx" | "UnlockFileEx" => {
            let ex = name.ends_with("Ex");
            let acquire = name.starts_with("Lock");
            let argc = if ex && acquire { 6 } else { 5 };
            if !vm
                .files
                .handles
                .get(&handle)
                .is_some_and(|file| vm.files.store.database_file(&file.key))
            {
                fail!(6, 0, argc);
            }
            let (offset, length, exclusive) = if ex {
                let flags = if acquire { a[1] as u32 } else { 0 };
                if flags & !3 != 0 || a[argc - 4] as u32 != 0 {
                    fail!(87, 0, argc);
                }
                (
                    ranges::offset(vm, a[argc - 1])?,
                    ranges::pair(a[argc - 3], a[argc - 2]),
                    flags & 2 != 0,
                )
            } else {
                (ranges::pair(a[1], a[2]), ranges::pair(a[3], a[4]), true)
            };
            if let Err(code) = vm
                .files
                .locks
                .update(handle, offset, length, acquire, exclusive)
            {
                fail!(code, 0, argc);
            }
            (1, argc)
        }
        "GetFileType" => {
            if !vm.files.handles.contains_key(&handle) {
                fail!(6, 0, 1);
            }
            (1, 1)
        }
        "ReadFile" | "WriteFile" => {
            let count = a[2] as u32 as usize;
            if name == "WriteFile" && SHELL_HANDLES.contains(&handle) && count > MAX_SHELL {
                if a[3] != 0 {
                    vm.write_u32(a[3], 0)?;
                }
                fail!(112, 0, 5);
            }
            ensure!(
                count <= crate::MAX_FRAME && (a[4] == 0 || vm.files.store.is_database()),
                "unsupported virtual file request"
            );
            if a[3] != 0 {
                vm.write_u32(a[3], 0)?;
            }
            let Some(file) = vm.files.handles.get(&handle) else {
                fail!(6, 0, 5);
            };
            let pos = if a[4] == 0 {
                file.position
            } else {
                ensure!(
                    vm.files.store.allows(&file.key),
                    "positional access outside guest database"
                );
                let pos = ranges::offset(vm, a[4])?;
                if pos > MAX_STATE as u64 {
                    fail!(131, 0, 5);
                }
                pos as usize
            };
            if vm.files.store.database_file(&file.key)
                && vm
                    .files
                    .locks
                    .denied(handle, pos, count, name == "WriteFile")
            {
                fail!(33, 0, 5);
            }
            let n = if name == "WriteFile" {
                if !file.write {
                    fail!(ACCESS_DENIED, 0, 5);
                }
                if file.key == SHELL && pos + count > MAX_SHELL {
                    fail!(112, 0, 5);
                }
                if pos + count > MAX_STATE {
                    vm.files.store.invalidate();
                    fail!(112, 0, 5);
                }
                if count != 0 {
                    let len = vm.files.bytes(&file.key).unwrap().len().max(pos + count);
                    let input = vm.read(a[1], count)?;
                    match vm.files.resize(handle, len) {
                        Ok(data) => data[pos..pos + count].copy_from_slice(&input),
                        Err(code) => fail!(code, 0, 5),
                    }
                }
                count
            } else {
                if !file.read {
                    fail!(ACCESS_DENIED, 0, 5);
                }
                let data = vm.files.bytes(&file.key).unwrap();
                let n = data.len().saturating_sub(pos).min(count);
                if n != 0 {
                    let bytes = data[pos..pos + n].to_vec();
                    vm.write(a[1], &bytes)?;
                }
                n
            };
            vm.files.handles.get_mut(&handle).unwrap().position = pos + n;
            if a[4] != 0 {
                vm.write_ptr(a[4], 0)?;
                vm.write_ptr(a[4] + if vm.image.is64 { 8 } else { 4 }, n as u64)?;
            }
            if a[3] != 0 {
                vm.write_u32(a[3], n as u32)?;
            }
            (1, 5)
        }
        "GetFileSize" | "GetFileSizeEx" => {
            let extended = name == "GetFileSizeEx";
            let Some(file) = vm.files.handles.get(&handle) else {
                fail!(6, if extended { 0 } else { INVALID32 }, 2);
            };
            let size = vm.files.bytes(&file.key).unwrap().len();
            if extended {
                if a[1] == 0 {
                    fail!(87, 0, 2);
                }
                vm.write(a[1], &(size as i64).to_le_bytes())?;
                (1, 2)
            } else {
                if a[1] != 0 {
                    vm.write_u32(a[1], 0)?;
                }
                (size as u64, 2)
            }
        }
        "SetFilePointer" => {
            let Some(file) = vm.files.handles.get(&handle) else {
                fail!(6, INVALID32, 4);
            };
            let base = match a[3] {
                0 => 0,
                1 => file.position,
                2 => vm.files.bytes(&file.key).unwrap().len(),
                _ => fail!(87, INVALID32, 4),
            };
            let offset = if a[2] != 0 {
                (i64::from(vm.word(a[2])?) << 32) | i64::from(a[1] as u32)
            } else {
                i64::from(a[1] as i32)
            };
            let position = (base as i64).saturating_add(offset);
            let max = if file.key == SHELL && vm.files.catalog.shell.is_some() {
                MAX_SHELL
            } else if vm.files.store.allows(&file.key) {
                MAX_STATE
            } else {
                crate::catalog::MAX_DICTIONARY
            };
            if !(0..=max as i64).contains(&position) {
                if file.write && file.key != SHELL {
                    vm.files.store.invalidate();
                }
                fail!(131, INVALID32, 4);
            }
            vm.files.handles.get_mut(&handle).unwrap().position = position as usize;
            if a[2] != 0 {
                vm.write_u32(a[2], 0)?;
            }
            (position as u64, 4)
        }
        "SetEndOfFile" | "FlushFileBuffers" => {
            let Some(file) = vm.files.handles.get(&handle) else {
                fail!(6, 0, 1);
            };
            if !file.write {
                fail!(ACCESS_DENIED, 0, 1);
            }
            if name == "SetEndOfFile" {
                let position = file.position;
                if let Err(code) = vm.files.resize(handle, position) {
                    fail!(code, 0, 1);
                }
            }
            (1, 1)
        }
        _ => return Ok(None),
    };
    Ok(Some(ans))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn shell_edit_is_ephemeral_and_independent_of_saves() {
        let mut fs = Files::new(Store::shiori("yaya.dll", &[]).unwrap());
        let save = "yaya_variable.cfg";
        fs.store.truncate(save);
        fs.store.resize(save, 1).unwrap()[0] = 7;
        let previous = fs.snapshot();
        let path = r"C:\Ourin\Module\OurinShell\descript.txt";
        assert_eq!(fs.open(path, 0x40000000, 0, 2), Err(NOT_FOUND));
        let input = b"sakura.balloon.offsetx,20\r\n";
        let output = b"kero.balloon.offsety,272\r\n";
        fs.catalog.begin_shell(input.to_vec(), &fs.store);
        assert_eq!(fs.bytes(SHELL), Some(input.as_slice()));
        assert_eq!(fs.catalog.info("ourinshell", &fs.store).unwrap().attr, 0x10);
        assert_eq!(
            fs.catalog.find("ourinshell/*.txt", &fs.store)[0].size,
            input.len()
        );
        assert_eq!(fs.catalog.info(SHELL, &fs.store).unwrap().attr, 0x20);
        let (h, _) = fs.open(path, 0xc0000000, 0, 2).unwrap();
        assert!(fs.bytes(SHELL).unwrap().is_empty());
        fs.resize(h, output.len()).unwrap().copy_from_slice(output);
        assert_eq!(fs.bytes(SHELL).unwrap(), output);
        fs.handles.remove(&h);
        assert_eq!(fs.finish_shell(), output);
        assert_eq!(fs.snapshot(), previous);
        assert_eq!(fs.bytes(SHELL), None);
        assert!(fs.catalog.find("ourinshell/*", &fs.store).is_empty());
        assert_eq!(fs.open(path, 0x80000000, 0, 3), Err(NOT_FOUND));
        fs.catalog.begin_shell(input.to_vec(), &fs.store);
        assert_eq!(fs.finish_shell(), input);
    }

    #[test]
    fn shell_conflict_never_overlays_a_dictionary_or_folder() {
        for conflict in ["OurinShell/Descript.TXT", "ourinshell/descript.txt/sub.dic"] {
            let mut fs = Files::new(Store::legacy(false, vec![]));
            fs.catalog.attach(conflict, vec![3], &fs.store).unwrap();
            fs.catalog.begin_shell(vec![1], &fs.store);
            assert!(fs.open(SHELL, 0x40000000, 0, 2).is_err());
            assert!(fs.finish_shell().is_empty());
            assert_eq!(fs.bytes(&conflict.to_lowercase()), Some(&[3][..]));
        }
        let mut fs = Files::new(Store::legacy(false, vec![]));
        fs.catalog
            .attach("OurinShell/input.dic", vec![5], &fs.store)
            .unwrap();
        fs.catalog.begin_shell(vec![1], &fs.store);
        assert_eq!(fs.catalog.find("ourinshell", &fs.store).len(), 1);
        for bad in [
            "ourinshell/input.dic",
            "ourinshell/../descript.txt",
            "descript.txt",
            "ourinshell/other.txt",
        ] {
            assert!(fs.open(bad, 0x40000000, 0, 2).is_err());
        }
        assert_eq!(fs.finish_shell(), vec![1]);
        assert_eq!(fs.bytes("ourinshell/input.dic"), Some(&[5][..]));
    }

    #[test]
    fn shell_leaks_overflow_and_io_errors_drop_only_the_scratch_result() {
        let mut fs = Files::new(Store::shiori("satori.dll", &[]).unwrap());
        fs.catalog.begin_shell(vec![1], &fs.store);
        let (stale, _) = fs.open(SHELL, 0x80000000, 1, 3).unwrap();
        assert!(fs.finish_shell().is_empty());
        assert!(!fs.handles.contains_key(&stale));
        fs.catalog.begin_shell(vec![2], &fs.store);
        let (h, _) = fs.open(SHELL, 0x40000000, 0, 2).unwrap();
        assert_ne!(h, stale);
        assert_eq!(fs.resize(stale, 1), Err(6));
        assert_eq!(fs.resize(h, MAX_SHELL).unwrap().len(), MAX_SHELL);
        assert_eq!(fs.resize(h, MAX_SHELL + 1), Err(112));
        fs.handles.remove(&h);
        assert!(fs.finish_shell().is_empty());
        fs.catalog.begin_shell(vec![3], &fs.store);
        let (h, _) = fs.open(SHELL, 0x40000000, 0, 3).unwrap();
        fs.record_io_failure("WriteFile", h);
        fs.handles.remove(&h);
        assert!(fs.finish_shell().is_empty());
        assert!(!fs.pending_snapshot());
        assert!(fs.store.items.is_empty());
    }

    #[test]
    fn paths_never_escape_the_private_blob() {
        let mut fs = Files::new(Store::legacy(true, vec![]));
        for path in [
            r"..\values.dat",
            r"C:\Windows\values.dat",
            "/values.dat",
            r"C:\Ourin\Module\..\values.dat",
            r"\\server\values.dat",
            "other.dat",
        ] {
            assert!(fs.open(path, 0xc0000000, 0, 1).is_err());
        }
        let p = r"c:\ourin\module\VALUES.DAT";
        assert!(fs.open(p, 0xc0000000, 0, 1).is_ok());
        assert!(fs.open(p, 0xc0000000, 0, 3).is_err());
        assert!(Files::new(Store::legacy(false, vec![]))
            .open(p, 0xc0000000, 0, 1)
            .is_err());
    }

    #[test]
    fn backup_only_reads_closed_matching_private_slots() {
        const DATA: &str = "satori_savedata.txt";
        const BACKUP: &str = "satori_savebackup.txt";
        let mut fs = Files::new(Store::shiori("satori.dll", &[]).unwrap());
        fs.catalog.attach("dic.txt", vec![3], &fs.store).unwrap();
        assert_eq!(fs.backup(DATA, BACKUP, false), Err(NOT_FOUND));
        for (key, byte) in [(DATA, 1), (BACKUP, 2)] {
            fs.store.truncate(key);
            fs.store.resize(key, 1).unwrap()[0] = byte;
        }
        let before = fs.store.items.clone();
        for name in [DATA, BACKUP] {
            for access in [0x80000000, 0x40000000] {
                let (handle, _) = fs.open(name, access, 3, 3).unwrap();
                assert_eq!(fs.backup(DATA, BACKUP, false), Err(32));
                fs.handles.remove(&handle);
            }
        }
        for path in [
            r"C:\outside\satori_savedata.txt",
            r"\\server\satori_savebackup.txt",
            "../satori_savedata.txt",
            "other/satori_savebackup.txt",
            "satori_savedata.sat",
            "satori_savebackup.sat",
            "satori_savedata.tmp",
            "dic.txt",
        ] {
            assert_eq!(fs.backup(path, BACKUP, false), Err(ACCESS_DENIED));
            assert_eq!(fs.backup(DATA, path, false), Err(ACCESS_DENIED));
        }
        assert_eq!(fs.backup(BACKUP, DATA, false), Err(ACCESS_DENIED));
        assert_eq!(fs.store.items, before);
        assert_eq!(fs.bytes("dic.txt"), Some(&[3][..]));
        fs.backup(DATA, r"C:\Ourin\Module\SATORI_SAVEBACKUP.TXT", false)
            .unwrap();
        assert_eq!(fs.bytes(BACKUP), Some(&[1][..]));
        assert_eq!(fs.bytes(DATA), Some(&[1][..]));
    }

    #[test]
    fn replace_requires_closed_private_satori_slots_and_supported_flags() {
        let mut fs = Files::new(Store::shiori("satori.dll", &[]).unwrap());
        const TEMP: &str = "satori_savedata.tmp";
        const DATA: &str = "satori_savedata.txt";
        for (name, byte) in [(TEMP, 1), (DATA, 2)] {
            fs.store.truncate(name);
            fs.store.resize(name, 1).unwrap()[0] = byte;
        }
        fs.catalog.attach("dic.txt", vec![3], &fs.store).unwrap();
        let before = fs.store.items.clone();
        for flags in [2, 3, 4, 5, 8, 9, 16, 32, u32::MAX] {
            assert_eq!(fs.rotate(TEMP, Some(DATA), flags), Err(87));
        }
        assert_eq!(fs.rotate(TEMP, None, 1), Err(87));
        assert_eq!(fs.rotate(TEMP, Some(DATA), 0), Err(183));
        for path in [
            r"..\satori_savedata.txt",
            r"C:\Other\satori_savedata.txt",
            "dir/satori_savedata.txt",
            "dic.txt",
            "yaya_variable.cfg",
            "satori_savebackup.txt",
        ] {
            assert_eq!(fs.rotate(TEMP, Some(path), 1), Err(ACCESS_DENIED));
            assert_eq!(fs.rotate(path, Some(DATA), 1), Err(ACCESS_DENIED));
        }
        for name in [TEMP, DATA] {
            let (handle, _) = fs.open(name, 0x80000000, 1, 3).unwrap();
            assert_eq!(fs.rotate(TEMP, Some(DATA), 1), Err(32));
            fs.handles.remove(&handle);
        }
        assert_eq!(fs.store.items, before);
        assert_eq!(fs.bytes("dic.txt"), Some(&[3][..]));
        fs.rotate(r"C:\Ourin\Module\SATORI_SAVEDATA.tmp", Some(DATA), 1)
            .unwrap();
        assert_eq!(fs.bytes(DATA), Some(&[1][..]));
        assert_eq!(fs.bytes(TEMP), None);
        assert!(!fs.snapshot().is_empty());
    }

    #[test]
    fn ignored_write_failure_cannot_publish_partial_contents() {
        for operation in ["WriteFile", "SetEndOfFile", "FlushFileBuffers"] {
            let mut fs = Files::new(Store::shiori("aya.dll", &[]).unwrap());
            fs.record_io_failure("CreateFileA", HANDLE);
            fs.store.truncate("aya_variable.cfg");
            fs.store.resize("aya_variable.cfg", 1).unwrap()[0] = 1;
            assert!(!fs.snapshot().is_empty());
            fs.record_io_failure(operation, HANDLE);
            let mut out = vec![];
            crate::finish_output(&mut out, &fs, true, true).unwrap();
            assert_eq!(out, 8u32.to_le_bytes());
        }
    }

    #[test]
    fn open_save_handles_fail_shutdown_but_dictionary_handles_are_not_saves() {
        let mut fs = Files::new(Store::shiori("yaya.dll", &[]).unwrap());
        let key = "yaya_variable.cfg";
        fs.store.truncate(key);
        fs.store.resize(key, 1).unwrap()[0] = 9;
        let previous = fs.snapshot();
        for access in [0x40000000, 0x80000000] {
            let mut restored = Files::new(Store::shiori("yaya.dll", &previous).unwrap());
            restored
                .catalog
                .attach("test.dic", vec![1], &restored.store)
                .unwrap();
            restored.open("test.dic", 0x80000000, 1, 3).unwrap();
            let (handle, _) = restored.open(key, access, 0, 3).unwrap();
            let mut out = vec![];
            crate::finish_output(&mut out, &restored, true, true).unwrap();
            assert_eq!(out, 8u32.to_le_bytes());
            restored.handles.remove(&handle);
            out.clear();
            crate::finish_output(&mut out, &restored, true, true).unwrap();
            assert_eq!(out, [0; 8]);
        }
    }

    #[test]
    fn shiori_paths_are_private_and_require_closed_handles() {
        let mut fs = Files::new(Store::shiori("yaya.dll", &[]).unwrap());
        for path in ["Yaya_Variable.CFG", "aya_variable.cfg/file.txt"] {
            assert!(fs.catalog.attach(path, vec![1], &fs.store).is_err());
        }
        for allowed in ["yaya.txt", "satori_savedata.txt", "test/YAYA_variable.cfg"] {
            fs.catalog.attach(allowed, vec![7], &fs.store).unwrap();
        }
        for name in [
            "yaya.txt",
            "other.cfg",
            "values.dat",
            "satori_savedata.txt",
            r"..\yaya_variable.cfg",
            "dir/yaya_variable.cfg",
        ] {
            assert!(fs.open(name, 0x40000000, 0, 2).is_err());
        }
        let name = "yaya_variable.cfg";
        let (h, _) = fs
            .open(r"C:\Ourin\Module\YAYA_variable.cfg", 0x40000000, 0, 2)
            .unwrap();
        fs.store.resize(name, 2).unwrap().copy_from_slice(b"ok");
        assert!(fs.snapshot().is_empty());
        fs.handles.remove(&h);
        assert_eq!(fs.catalog.find("*.cfg", &fs.store)[0].size, 2);
        let blob = fs.snapshot();
        assert!(!blob.is_empty());
        let mut restored = Files::new(Store::shiori("yaya.dll", &blob).unwrap());
        assert_eq!(restored.bytes(name), Some(&b"ok"[..]));
        restored.open(name, 0x40000000, 0, 2).unwrap();
        assert_eq!(restored.bytes(name), Some(&[][..]));
        assert_eq!(fs.bytes("yaya.txt"), Some(&[7][..]));
    }
}
