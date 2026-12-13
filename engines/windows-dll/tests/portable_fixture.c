// Test-only DLL with the same wire replies as ../fixture.c, built without an SDK
// or a CRT. All paths and packets belong to the guest address space.
typedef void *HGLOBAL;
typedef __SIZE_TYPE__ SIZE_T;
typedef int BOOL;
#define API __declspec(dllexport)
#define IMPORT __declspec(dllimport)
IMPORT HGLOBAL __stdcall GlobalAlloc(unsigned flags, SIZE_T n);
IMPORT HGLOBAL __stdcall GlobalFree(HGLOBAL ptr);
IMPORT SIZE_T __stdcall GlobalSize(HGLOBAL ptr);
IMPORT __declspec(noreturn) void __stdcall ExitProcess(unsigned code);
#if defined(OURIN_UNSUPPORTED) || defined(OURIN_DIALOG)
IMPORT int __stdcall MessageBoxA(void *, const char *, const char *, unsigned);
#endif
#ifdef OURIN_DIALOG
typedef const __WCHAR_TYPE__ *Wide;
struct Params {
    unsigned size;
    void *owner, *instance;
    Wide text, caption;
    unsigned type;
    Wide icon;
    SIZE_T context;
    void *callback;
    unsigned language;
};
IMPORT int __stdcall MessageBoxW(void *, Wide, Wide, unsigned);
IMPORT int __stdcall MessageBoxExA(void *, const char *, const char *, unsigned, unsigned short);
IMPORT int __stdcall MessageBoxIndirectW(const struct Params *);
#endif

#if defined(OURIN_FIRSTLOAD) || defined(OURIN_RESOURCE)
typedef void *HANDLE;
#define INVALID_HANDLE_VALUE ((HANDLE)(SIZE_T)-1)
IMPORT HANDLE __stdcall CreateFileW(const __WCHAR_TYPE__ *, unsigned, unsigned, void *, unsigned, unsigned, HANDLE);
IMPORT BOOL __stdcall ReadFile(HANDLE, void *, unsigned, unsigned *, void *);
IMPORT BOOL __stdcall WriteFile(HANDLE, const void *, unsigned, unsigned *, void *);
IMPORT BOOL __stdcall CloseHandle(HANDLE);
#endif

#ifdef OURIN_FIRSTLOAD
// The helper owns persistence. This guest sees only the virtual module directory.
// First launch creates the seed and reports a load failure; the next must read it.
static BOOL load_shared_value(void) {
    static const __WCHAR_TYPE__ path[] = L"C:\\Ourin\\Module\\values.dat";
    unsigned size = 0;
    HANDLE file = CreateFileW(path, 0x40000000u, 0, 0, 1, 0, 0); // GENERIC_WRITE, CREATE_NEW
    if (file != INVALID_HANDLE_VALUE) {
        BOOL written = WriteFile(file, "init", 4, &size, 0);
        if (!CloseHandle(file) || !written || size != 4) ExitProcess(26);
        return 0;
    }
    file = CreateFileW(path, 0x80000000u, 0, 0, 3, 0, 0); // GENERIC_READ, OPEN_EXISTING
    if (file == INVALID_HANDLE_VALUE) return 0;
    char bytes[5];
    BOOL read = ReadFile(file, bytes, sizeof(bytes), &size, 0);
    return CloseHandle(file) && read && size == 4 && bytes[0] == 'i' && bytes[1] == 'n' &&
           bytes[2] == 'i' && bytes[3] == 't';
}
#endif

#ifdef OURIN_RESOURCE
// The neighboring text file exists on the host but is absent from the manifest.
// The traversal spelling would point to the authorized file after normalization.
static BOOL denied(const __WCHAR_TYPE__ *path, unsigned access) {
    HANDLE file = CreateFileW(path, access, 0, 0, 3, 0, 0); // OPEN_EXISTING
    if (file == INVALID_HANDLE_VALUE) return 1;
    CloseHandle(file);
    return 0;
}

static BOOL check_resource(void) {
    static const __WCHAR_TYPE__ path[] = L"C:\\Ourin\\Module\\辞書\\input.dic";
    if (!denied(path, 0x40000000u) ||
        !denied(L"C:\\Ourin\\Module\\辞書\\..\\辞書\\input.dic", 0x80000000u) ||
        !denied(L"C:\\Ourin\\Module\\辞書\\neighbor.txt", 0x80000000u)) return 0;
    HANDLE file = CreateFileW(path, 0x80000000u, 0, 0, 3, 0, 0); // GENERIC_READ, OPEN_EXISTING
    if (file == INVALID_HANDLE_VALUE) return 0;
    unsigned size = 0;
    char bytes[5];
    BOOL read = ReadFile(file, bytes, sizeof(bytes), &size, 0);
    return CloseHandle(file) && read && size == 4 && bytes[0] == 'r' && bytes[1] == 'e' &&
           bytes[2] == 'a' && bytes[3] == 'd';
}
#endif

static unsigned count;
static BOOL version_seen;
static BOOL moved;

#ifndef OURIN_REQUEST_ONLY
#ifdef OURIN_MULTI_ONLY
#define CLASSIC static
#else
#define CLASSIC API
#endif
CLASSIC BOOL __cdecl loadu(HGLOBAL path, long length) {
    BOOL ok = length > 3 && (SIZE_T)length <= GlobalSize(path) &&
              ((const char *)path)[length - 1] == '\\';
    GlobalFree(path);
#ifdef OURIN_UNSUPPORTED
    // Negative test: without opt-in, a GUI request must not reach the user.
    if (!ok) return 0;
    MessageBoxA(0, "Unsupported import", "Ourin test", 0);
    return 0;
#elif defined(OURIN_FIRSTLOAD)
    return ok && load_shared_value();
#elif defined(OURIN_RESOURCE)
    return ok && check_resource();
#else
    return ok;
#endif
}
#ifndef OURIN_MULTI_ONLY
API BOOL __cdecl load(HGLOBAL path, long length) {
    (void)length;
    GlobalFree(path);
    return 0; // loadu must take precedence
}
API BOOL __cdecl unload(void) { return 1; }
#endif
#endif

// Search within the supplied byte count, including when there is no trailing NUL.
static __declspec(noinline) BOOL contains(const char *s, long length, const char *needle) {
    for (long i = 0; i < length && s[i]; ++i) {
        long j = 0;
        while (needle[j] && j < length - i && s[i + j] == needle[j]) ++j;
        if (!needle[j]) return 1;
    }
    return 0;
}

static HGLOBAL respond(const char *s, long *length) {
    long size = 0;
    while (s[size]) ++size;
    *length = size;
    char *result = GlobalAlloc(0, (SIZE_T)size);
    if (result) {
        for (long i = 0; i < size; ++i) result[i] = s[i];
    }
    return result;
}

#ifdef OURIN_MULTI_ONLY
static
#else
API
#endif
HGLOBAL __cdecl request(HGLOBAL packet, long *length) {
    const char *response = 0;
    if (*length < 0 || (SIZE_T)*length > GlobalSize(packet)) ExitProcess(25);
#define HAS(text) contains((const char *)packet, *length, text)
#ifdef OURIN_DIALOG
    if (HAS("ID: OnBoot\r\n") || HAS("ID: OnFirstBoot\r\n") ||
        HAS("ID: OnDialog")) {
        int id;
        if (HAS("ID: OnDialogA\r\n")) {
            id = MessageBoxExA(0, "\x82\xa0", "Ourin", 1, 0);
        } else if (HAS("ID: OnDialogIndirect\r\n")) {
            const struct Params params = {sizeof(struct Params), 0, 0, L"もう一度", L"確認", 5, 0, 0, 0, 0};
            id = MessageBoxIndirectW(&params);
        } else {
            id = MessageBoxW(0, L"テスト用の桜を表示しますか？", L"表示テスト", 0x124);
            if (HAS("ID: OnDialogTwice\r\n")) (void)MessageBoxA(0, "again", "", 0);
        }
        GlobalFree(packet);
        const char *reply = id == 6 ? "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \\0\\s[0]桜を表示しました。\\e\r\n\r\n" :
                            id == 7 ? "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \\0\\s[0]いいえを受け取りました。\\e\r\n\r\n" :
                            id == 4 ? "SHIORI/3.0 200 OK\r\nValue: retry\r\n\r\n" :
                            id == 1 ? "SHIORI/3.0 200 OK\r\nValue: ok\r\n\r\n" :
                            id == 2 ? "SHIORI/3.0 200 OK\r\nValue: cancel\r\n\r\n" :
                                      "SHIORI/3.0 200 OK\r\nValue: no reply\r\n\r\n";
        return respond(reply, length);
    }
#endif
    if (HAS("ID: OnTimeout\r\n")) {
        // Force the host's instruction/time budget to expire without Sleep or I/O.
        for (volatile unsigned i = 0; i < 0xffffffffu; ++i) {}
    }
    if (HAS("ID: OnExit\r\n")) ExitProcess(23);
    if (HAS("ID: OnBadLength\r\n") || HAS("ID: OnNegativeLength\r\n") ||
        HAS("ID: OnShortBuffer\r\n")) {
        long invalid = HAS("ID: OnNegativeLength\r\n") ? -1 :
                       HAS("ID: OnShortBuffer\r\n") ? 4096 : 90000000;
        GlobalFree(packet);
        *length = invalid;
        return GlobalAlloc(0, 1);
    }
    if (HAS("GET Version SHIORI/2.0")) {
        response = "SHIORI/3.0 400 Bad Request\r\n\r\n";
    } else if (HAS("GET Sentence SHIORI/2.2") && HAS("Event: OnBoot\r\n")) {
        response = "SHIORI/2.2 200 OK\r\nSentence: legacy\r\n\r\n";
    } else if (HAS("ID: OnInitialize\r\n")) {
        response = "SHIORI/3.0 200 OK\r\nValueNotify: \\![gamepad,keyassign,w,A]\r\n\r\n";
    } else if (HAS("ID: OnFirstBoot\r\n") || (HAS("ID: OnBoot\r\n") && HAS("Reference0: master"))) {
        response = "SHIORI/3.0 200 OK\r\nValue: \\0\\s[0]\\_q\\![move,--X=8,--base=me,--time=50,--event=step]ready\\e\r\n\r\n";
    } else if (HAS("ID: OnMoveComplete\r\n") && HAS("Reference0: step\r\n") && HAS("Reference2: complete\r\n")) {
        moved = 1;
        response = "SHIORI/3.0 204 No Content\r\n\r\n";
    } else if (moved && HAS("ID: OnGamepadButtonDown\r\n") && HAS("Reference0: 4\r\n") &&
               HAS("Reference1: A\r\n") && HAS("Reference2: keyboard\r\n")) {
        response = "SHIORI/3.0 200 OK\r\nValue: \\0\\_qpressed\\e\r\n\r\n";
    } else if (HAS("GET SHIORI/3.0") && HAS("ID: OnBoot\r\n")) {
        response = count++ ? "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: second\r\n\r\n"
                           : "SHIORI/3.0 200 OK\r\nCharset: Shift_JIS\r\nValue: \x82\xa0\r\n\r\n";
    } else if (HAS("SHIORI/3.")) {
        response = "SHIORI/3.0 204 No Content\r\n\r\n";
    } else if (HAS("PLUGIN/2.0\r\n")) {
        response = HAS("ID: OnMenuExec\r\n")
            ? "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nScript: \\0menu\\e\r\n\r\n"
            : "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nValue: fixture\r\n\r\n";
    } else if (HAS("GET Version SAORI/1.0")) {
        response = version_seen ? "SAORI/1.0 400 Bad Request\r\n\r\n" : "SAORI/1.0 200 OK\r\n\r\n";
        version_seen = 1;
    } else if (version_seen && HAS("EXECUTE SAORI/1.0") && HAS("Argument0: test\r\n")) {
        response = "SAORI/1.0 200 OK\r\nResult: echoed\r\n\r\n";
    }
#undef HAS
    if (!response) return packet; // Preserve arbitrary bytes and embedded NULs.
    GlobalFree(packet);
    return respond(response, length);
}

#ifdef OURIN_MULTI_ONLY
API long __cdecl multi_loadu(HGLOBAL path, long n) {
    return loadu(path, n) ? 37 : -1;
}
API HGLOBAL __cdecl multi_request(long id, HGLOBAL packet, long *n) {
    if (id != 37) ExitProcess(24);
    return request(packet, n);
}
API BOOL __cdecl multi_unload(long id) { return id == 37; }
#endif
