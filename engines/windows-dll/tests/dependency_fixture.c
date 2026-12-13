// Guest-only, no SDK or C runtime. All DLLs deliberately share one preferred
// base. The volatile pointer forces an absolute relocation even on x64.
#define EXPORT __declspec(dllexport)
#define IMPORT __declspec(dllimport)
typedef void *Handle;
typedef int (__cdecl *Probe)(int *);
IMPORT Handle __stdcall LoadLibraryA(const char *);
IMPORT Handle __stdcall LoadLibraryW(const __WCHAR_TYPE__ *);
IMPORT Handle __stdcall LoadLibraryExA(const char *, Handle, unsigned);
IMPORT Handle __stdcall LoadLibraryExW(const __WCHAR_TYPE__ *, Handle, unsigned);
IMPORT Handle __stdcall GetModuleHandleA(const char *);
IMPORT unsigned __stdcall GetModuleFileNameA(Handle, char *, unsigned);
IMPORT Probe __stdcall GetProcAddress(Handle, const char *);
IMPORT int __stdcall FreeLibrary(Handle);
IMPORT int __stdcall DisableThreadLibraryCalls(Handle);
IMPORT Handle __stdcall CreateFileA(const char *, unsigned, unsigned, void *, unsigned, unsigned, Handle);
IMPORT int __stdcall ReadFile(Handle, void *, unsigned, unsigned *, void *);
IMPORT int __stdcall CloseHandle(Handle);
IMPORT int __stdcall WideCharToMultiByte(unsigned, unsigned, const __WCHAR_TYPE__ *, int, char *, int, const char *, int *);

#if defined(PEER) || defined(REJECT) || defined(BRIDGE) || defined(LEAF) || defined(ORDINAL)
#ifdef BRIDGE
IMPORT int __cdecl leaf(void);
#endif
static int attached;
static int *volatile addr = &attached;
static int *sink;

int __stdcall DllMain(Handle image, unsigned reason, void *reserved) {
    (void)reserved;
    if (reason == 1) {
        if (!DisableThreadLibraryCalls(image) || *addr != 0) return 0;
#ifdef BRIDGE
        *addr = leaf();
        if (*addr != 41) return 0;
#else
        *addr = 41;
#endif
#ifdef REJECT
        return 0;
#endif
    } else if (reason == 0 && sink) {
        *sink += 1;
    }
    return 1;
}
#ifdef LEAF
EXPORT int __cdecl leaf(void) {
    return *addr;
}
#endif
#ifdef ORDINAL
int __cdecl spare(int *out) { (void)out; return 19; }
#else
EXPORT
#endif
int __cdecl probe(int *out) {
    sink = out;
    return ++*addr;
}
#else
#if defined(STATIC) || defined(BYORDINAL)
IMPORT int __cdecl probe(int *);
#endif
static int check(void) {
    if (LoadLibraryA("C:\\private\\peer.dll") || LoadLibraryA("../peer.dll") ||
        LoadLibraryA("C:\\Ourin\\Module\\..\\peer.dll") || LoadLibraryW(L"unknown.dll"))
        return 0;
#ifdef SUBFOLDER
    const char *path = "C:\\Ourin\\Module\\sub\\peer.dll";
    if (LoadLibraryA("peer.dll") || GetModuleHandleA("peer.dll") ||
        LoadLibraryExA("sub\\peer.dll", 0, 8) || LoadLibraryExA(path, 0, 2) ||
        LoadLibraryExA(path, (Handle)1, 0) || LoadLibraryExW(L"C:\\other\\peer.dll", 0, 8) ||
        LoadLibraryExA("C:\\Ourin\\Module\\sub\\..\\sub\\peer.dll", 0, 8)) return 0;
    if (CreateFileA(path, 0x40000000, 0, 0, 3, 0, 0) != (Handle)-1) return 0;
    Handle file = CreateFileA(path, 0x80000000, 1, 0, 3, 0, 0);
    unsigned size = 0;
    char buf[56];
    if (file == (Handle)-1 || !ReadFile(file, buf, 2, &size, 0) || !CloseHandle(file) ||
        size != 2 || buf[0] != 'M' || buf[1] != 'Z') return 0;
    Handle h = LoadLibraryExW(L"C:\\Ourin\\Module\\SUB\\peer.dll", 0, 8);
    if (!h || GetModuleHandleA("sub\\peer.dll") != h || GetModuleHandleA("peer.dll") ||
        LoadLibraryExA("sub/peer.dll", 0, 0) != h || !FreeLibrary(h)) return 0;
    unsigned n = GetModuleFileNameA(h, buf, sizeof(buf));
    if (!n || n >= sizeof(buf)) return 0;
    for (unsigned i = 0; i <= n; ++i) if (path[i] != buf[i]) return 0;
    Probe call = GetProcAddress(h, "probe");
    return call && call(0) == 42 && FreeLibrary(h) &&
           !GetProcAddress(h, "probe") && !GetModuleHandleA("sub\\peer.dll");
#elif defined(BYORDINAL)
    Handle h = GetModuleHandleA("ordinal");
    return h && probe(0) == 42 && !GetProcAddress(h, "probe");
#elif defined(LATEORDINAL)
    Handle h = LoadLibraryA("ordinal");
    if (!h || GetProcAddress(h, "probe") || GetProcAddress(h, 0) ||
        GetProcAddress(h, (const char *)36) || GetProcAddress(h, (const char *)38) ||
        GetProcAddress(h, (const char *)40)) return 0;
    Probe call = GetProcAddress(h, (const char *)37);
    Probe other = GetProcAddress(h, (const char *)39);
    return call && other && call(0) == 42 && other(0) == 19 &&
           FreeLibrary(h) && !GetProcAddress(h, (const char *)37);
#elif defined(EXACTTEXT)
    const __WCHAR_TYPE__ *text = L"\u685c\\\u00a5";
    char buf[5];
    int changed = 0;
    if (WideCharToMultiByte(932, 0x400, text, -1, 0, 0, 0, 0) != 5 ||
        WideCharToMultiByte(932, 0x400, text, -1, buf, 4, 0, 0) ||
        WideCharToMultiByte(65001, 0x400, text, -1, 0, 0, 0, 0) ||
        WideCharToMultiByte(932, 0x400, text, -1, buf, 5, "!", &changed) != 5) return 0;
    return changed == 1 && (unsigned char)buf[0] == 0x8d && (unsigned char)buf[1] == 0xf7 &&
           buf[2] == '\\' && buf[3] == '!' && buf[4] == 0;
#elif defined(STATIC)
    Handle initial = GetModuleHandleA("pEeR.Dll");
    if (!initial || probe(0) != 42 || FreeLibrary(initial)) return 0;
    Handle loaded = LoadLibraryA("peer.dll");
    return loaded == initial && FreeLibrary(loaded) && probe(0) == 43;
#elif defined(DENIED)
    return !LoadLibraryA("peer.dll") && !GetModuleHandleA("peer.dll");
#else
    int sink = 0;
    if (GetModuleHandleA("peer.dll")) return 0;
    Handle h = LoadLibraryW(L"C:\\Ourin\\Module\\PEER.DLL");
    if (!h || h != LoadLibraryA(".\\peer.dll") ||
        h != GetModuleHandleA("peer.dll") || GetProcAddress(h, "Probe")) return 0;
    Probe call = GetProcAddress(h, "probe");
    if (!call || call(&sink) != 42 || !FreeLibrary(h) || sink != 0 ||
        call(&sink) != 43 || !FreeLibrary(h) || sink != 1 ||
        GetProcAddress(h,"probe") || FreeLibrary(h) || GetModuleHandleA("peer.dll")) return 0;
    h = LoadLibraryA("peer.dll");
    call = GetProcAddress(h, "probe");
    return call && call(&sink) == 42 && FreeLibrary(h) && sink == 2;
#endif
}
EXPORT char *__cdecl request(char *buf, int *len) {
    if (*len == 1) buf[0] = check() ? 'Y' : 'N';
    return buf;
}
#endif
