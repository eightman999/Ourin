// One UKADOC module per Wine process. The host owns the protocol pipes,
// the DLL owns each input HGLOBAL and returns a new GMEM_FIXED buffer.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#include <stdint.h>
#include <string.h>

#define MAX_FRAME (16u * 1024u * 1024u)
typedef BOOL (__cdecl *Load)(HGLOBAL, long);
typedef HGLOBAL (__cdecl *Request)(HGLOBAL, long *);
typedef BOOL (__cdecl *Unload)(void);
typedef long (__cdecl *MultiLoad)(HGLOBAL, long);
typedef HGLOBAL (__cdecl *MultiRequest)(long, HGLOBAL, long *);
typedef BOOL (__cdecl *MultiUnload)(long);
typedef WCHAR *(__cdecl *DosPath)(const char *);
static HANDLE input, output;
static HMODULE module;
static Request request;
static Unload unload;
static long instance;
static MultiRequest multi_request;
static MultiUnload multi_unload;

static BOOL transfer(HANDLE h, void *buffer, DWORD size, BOOL writing) {
    BYTE *cursor = buffer;
    while (size) {
        DWORD n = 0;
        BOOL ok = writing ? WriteFile(h, cursor, size, &n, NULL) : ReadFile(h, cursor, size, &n, NULL);
        if (!ok || !n) return FALSE;
        cursor += n;
        size -= n;
    }
    return TRUE;
}

static BOOL send_word(DWORD n) { return transfer(output, &n, sizeof n, TRUE); }

// Verify the file as resolved by Wine, before calling even its DllMain.
static BOOL matches(HANDLE file, const BYTE *expected) {
    BCRYPT_ALG_HANDLE algorithm = NULL;
    BCRYPT_HASH_HANDLE hash = NULL;
    BYTE buffer[16384], digest[32];
    BOOL ok = FALSE;
    if (BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, NULL, 0) < 0 ||
        BCryptCreateHash(algorithm, &hash, NULL, 0, NULL, 0, 0) < 0) goto done;
    for (;;) {
        DWORD n = 0;
        if (!ReadFile(file, buffer, sizeof buffer, &n, NULL)) goto done;
        if (!n) break;
        if (BCryptHashData(hash, buffer, n, 0) < 0) goto done;
    }
    ok = BCryptFinishHash(hash, digest, sizeof digest, 0) >= 0 &&
         !memcmp(digest, expected, sizeof digest);
done:
    if (hash) BCryptDestroyHash(hash);
    if (algorithm) BCryptCloseAlgorithmProvider(algorithm, 0);
    return ok;
}

static DWORD start(BYTE *packet) {
    DosPath dos_path = (DosPath)(void *)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "wine_get_dos_file_name");
    WCHAR *path = dos_path ? dos_path((const char *)packet + 32) : NULL;
    if (!path) return 1;
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (file == INVALID_HANDLE_VALUE) return 2;
    BOOL verified = matches(file, packet);
    if (verified) module = LoadLibraryExW(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    CloseHandle(file);
    if (!verified) return 3;
    if (!module) return 4;

    // Classic entry points are preferred. A multi-only library gets one
    // instance in this process, with its id threaded through every call.
    request = (Request)(void *)GetProcAddress(module, "request");
    unload = (Unload)(void *)GetProcAddress(module, "unload");
    if (!request) {
        multi_request = (MultiRequest)(void *)GetProcAddress(module, "multi_request");
        multi_unload = (MultiUnload)(void *)GetProcAddress(module, "multi_unload");
        if (!multi_request || !multi_unload) return 5;
    }
    FARPROC entry = GetProcAddress(module, request ? "loadu" : "multi_loadu");
    UINT codepage = CP_UTF8;
    if (!entry) {
        entry = GetProcAddress(module, request ? "load" : "multi_load");
        codepage = GetOEMCP();
    }
    if (!entry && !request) return 5;
    WCHAR *separator = wcsrchr(path, L'\\');
    if (!separator) return 6;
    separator[1] = 0;
    if (!SetCurrentDirectoryW(path)) return 6;
    if (!entry) {
        // Stateless request-only DLL, like its native USL counterpart.
        HeapFree(GetProcessHeap(), 0, path);
        return 0;
    }
    BOOL substituted = FALSE;
    BOOL *used_default = codepage == CP_UTF8 ? NULL : &substituted;
    DWORD flags = codepage == CP_UTF8 ? 0 : WC_NO_BEST_FIT_CHARS;
    int size = WideCharToMultiByte(codepage, flags, path, -1, NULL, 0, NULL, used_default);
    if (size <= 1 || substituted) return 7;
    HGLOBAL directory = GlobalAlloc(GMEM_FIXED, size);
    if (!directory || !WideCharToMultiByte(codepage, flags, path, -1, directory, size, NULL, used_default)
        || substituted) return 7;
    HeapFree(GetProcessHeap(), 0, path);
    if (request) return ((Load)(void *)entry)(directory, size - 1) ? 0 : 8;
    instance = ((MultiLoad)(void *)entry)(directory, size - 1);
    return instance > 0 ? 0 : 8;
}

// A plug-in can own a hidden window. Keep the loading thread pumping
// messages even while idle, but enter request/unload on that same thread.
static HANDLE ready, consumed;
static HGLOBAL pending;
static DWORD length;
static DWORD WINAPI read_frames(void *ignored) {
    (void)ignored;
    for (;;) {
        DWORD n = 0;
        HGLOBAL data = NULL;
        if (transfer(input, &n, sizeof n, FALSE) && n && n <= MAX_FRAME) {
            data = GlobalAlloc(GMEM_FIXED | GMEM_ZEROINIT, n + 1);
            if (data && !transfer(input, data, n, FALSE)) { GlobalFree(data); data = NULL; }
        }
        pending = data;
        length = n;
        SetEvent(ready);
        if (!data || WaitForSingleObject(consumed, INFINITE) != WAIT_OBJECT_0) return 0;
    }
}

int main(void) {
    input = GetStdHandle(STD_INPUT_HANDLE);
    output = GetStdHandle(STD_OUTPUT_HANDLE);
    SetStdHandle(STD_OUTPUT_HANDLE, GetStdHandle(STD_ERROR_HANDLE));
    DWORD size;
    if (!transfer(input, &size, 4, FALSE) || size <= 32 || size > 65536) return 10;
    BYTE *packet = GlobalAlloc(GMEM_FIXED | GMEM_ZEROINIT, size + 1);
    if (!packet || !transfer(input, packet, size, FALSE) || memchr(packet + 32, 0, size - 32)) return 10;
    DWORD status = start(packet);
    GlobalFree(packet);
    if (status) {
        // Let the library finish its process-detach work (e.g. first-run
        // state creation) before the parent sees a failed initialization.
        if (module) FreeLibrary(module);
        send_word(status);
        return (int)status;
    }
    ready = CreateEventW(NULL, FALSE, FALSE, NULL);
    consumed = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!ready || !consumed) return 11;
    HANDLE reader = CreateThread(NULL, 0, read_frames, NULL, 0, NULL);
    if (!reader) return 11;
    CloseHandle(reader);
    if (!send_word(0)) return 11;
    for (;;) {
        DWORD result = MsgWaitForMultipleObjects(1, &ready, FALSE, INFINITE, QS_ALLINPUT);
        if (result == WAIT_OBJECT_0 + 1) {
            MSG message;
            while (PeekMessageW(&message, NULL, 0, 0, PM_REMOVE)) {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
            continue;
        }
        if (result != WAIT_OBJECT_0 || !pending) break;
        long n = (long)length;
        HGLOBAL answer = request ? request(pending, &n) : multi_request(instance, pending, &n);
        if (n < 0 || (DWORD)n > MAX_FRAME || (n && (!answer || GlobalSize(answer) < (SIZE_T)n))) return 12;
        BOOL sent = send_word((DWORD)n) && transfer(output, answer, (DWORD)n, TRUE);
        if (answer) GlobalFree(answer);
        if (!sent) break;
        SetEvent(consumed);
    }
    if (multi_unload) multi_unload(instance);
    else if (unload) unload();
    FreeLibrary(module);
    send_word(0);
    return 0;
}
