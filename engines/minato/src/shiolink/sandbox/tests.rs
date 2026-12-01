use super::*;
use std::fs::{File, OpenOptions};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::os::unix::{
    ffi::OsStrExt,
    fs::symlink,
    net::{UnixListener, UnixStream},
    process::CommandExt,
};
use std::process::Command;

const PROBE_DIRECTORY: &str = "OURIN_MINATO_PROBE_DIRECTORY";

#[test]
fn refuses_a_dictionary_directory_symlink_to_another_ghost() {
    let temp = tempfile::tempdir_in("/private/tmp").unwrap();
    let source = temp.path().join("source/ghost/master");
    let other = temp.path().join("other/ghost/master");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::create_dir_all(&other).unwrap();
    let redirected = source.join("engine");
    symlink(other, &redirected).unwrap();
    assert!(GhostScope::new(&redirected).is_err());
}

#[track_caller]
fn denied<T>(result: io::Result<T>) {
    match result {
        Err(error) if matches!(error.raw_os_error(), Some(libc::EPERM | libc::EACCES)) => {}
        Err(error) => panic!("expected sandbox denial, got {error}"),
        Ok(_) => panic!("sandbox operation succeeded"),
    }
}

fn executable_mapping(path: &Path) -> Result<(), String> {
    let path = CString::new(path.as_os_str().as_bytes()).unwrap();
    let library = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
    if library.is_null() {
        let error = unsafe { libc::dlerror() };
        assert!(!error.is_null());
        return Err(unsafe { CStr::from_ptr(error) }
            .to_string_lossy()
            .into_owned());
    }
    assert_eq!(unsafe { libc::dlclose(library) }, 0);
    Ok(())
}

#[track_caller]
fn mapping_denied(path: &Path) {
    let error = executable_mapping(path).expect_err("sandbox allowed loading a ghost library");
    let lowered = error.to_lowercase();
    assert!(
        lowered.contains("sandbox")
            || lowered.contains("operation not permitted")
            || lowered.contains("permission denied"),
        "unexpected map failure: {error}"
    );
}

#[test]
fn child_probe() {
    let Some(path) = std::env::var_os(PROBE_DIRECTORY) else {
        return;
    };
    let directory = PathBuf::from(path);
    let scope = GhostScope::new(&directory).unwrap();
    let outer = scope.root.parent().unwrap();
    let outside = outer.join("outside.txt");
    let executable = directory.join("untrusted-macho.dylib");
    assert_eq!(std::fs::read(&outside).unwrap(), b"outside");

    close_inherited_descriptors().unwrap();
    let external_macho = outer.join("outside-macho.dylib");
    let outside_socket = outer.join("outside.sock");
    UnixStream::connect(&outside_socket).unwrap();
    scope.enter().unwrap();

    assert_eq!(
        std::fs::read(directory.join("fixture.txt")).unwrap(),
        b"fixture"
    );
    std::fs::write(directory.join("allow-write"), b"fixture").unwrap();
    denied(std::fs::write(
        directory.parent().unwrap().join("outside-engine"),
        b"fixture",
    ));
    let shell = scope.root.join("shell.txt");
    assert_eq!(std::fs::read(&shell).unwrap(), b"shell");
    denied(OpenOptions::new().write(true).open(shell));
    denied(File::open(&outside));
    denied(OpenOptions::new().write(true).open(&outside));
    denied(File::open(directory.join("outside-link")));
    denied(
        OpenOptions::new()
            .write(true)
            .open(directory.join("outside-link")),
    );
    assert!(std::fs::metadata(&executable).unwrap().len() > 0);
    mapping_denied(&executable);
    mapping_denied(&external_macho);
    denied(TcpStream::connect((Ipv4Addr::LOCALHOST, 9)));
    denied(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)));
    denied(UnixListener::bind(directory.join("socket")));
    denied(UnixStream::connect(outside_socket));

    let child = unsafe { libc::fork() };
    if child == 0 {
        unsafe { libc::_exit(0) };
    }
    if child > 0 {
        unsafe { libc::waitpid(child, std::ptr::null_mut(), 0) };
        panic!("sandbox fork succeeded");
    }
    denied::<()>(Err(io::Error::last_os_error()));
    // The upstream parser uses an ordinary thread and still needs to run.
    assert!(std::thread::spawn(|| true).join().unwrap());
    denied::<()>(Err(Command::new("/usr/bin/true").env_clear().exec()));
    println!("minato seatbelt: ghost data read/write and parser threads allowed; outside read/write, symlink escape, internal/external executable maps, TCP, UNIX bind/connect, fork, and exec denied");
}

#[test]
fn production_policy_confines_the_ghost() {
    let temp = tempfile::tempdir_in("/private/tmp").unwrap();
    let root = temp.path().join("sample");
    let directory = root.join("ghost/master/engine");
    let current = std::env::current_exe().unwrap();
    std::fs::create_dir_all(&directory).unwrap();
    std::fs::write(root.join("shell.txt"), b"shell").unwrap();
    std::fs::write(directory.join("fixture.txt"), b"fixture").unwrap();
    let outside = temp.path().join("outside.txt");
    std::fs::write(&outside, b"outside").unwrap();
    symlink(&outside, directory.join("outside-link")).unwrap();
    let source = temp.path().join("canary.c");
    std::fs::write(&source, b"int ourin_minato_canary(void) { return 123; }\n").unwrap();
    let arch = if cfg!(target_arch = "aarch64") {
        "arm64"
    } else {
        "x86_64"
    };
    let inside = directory.join("untrusted-macho.dylib");
    let outside_macho = temp.path().join("outside-macho.dylib");
    assert!(Command::new("/usr/bin/clang")
        .args(["-arch", arch, "-dynamiclib", "-o"])
        .arg(&inside)
        .arg(source)
        .status()
        .unwrap()
        .success());
    assert!(Command::new("/usr/bin/codesign")
        .args(["--force", "--sign", "-"])
        .arg(&inside)
        .status()
        .unwrap()
        .success());
    std::fs::copy(&inside, &outside_macho).unwrap();
    // The child must begin with an empty dyld cache for these two files.
    executable_mapping(&inside).unwrap();
    executable_mapping(&outside_macho).unwrap();
    let _listener = UnixListener::bind(temp.path().join("outside.sock")).unwrap();
    let output = Command::new(current)
        .args(["--exact", "sandbox::tests::child_probe", "--nocapture"])
        .env(PROBE_DIRECTORY, &directory)
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success() && stdout.contains("minato seatbelt:"),
        "{stdout}\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    print!("{stdout}");
}
