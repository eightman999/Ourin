// SDK-free static TLS fixture, only for the Ourin guest. No CRT or Windows host.
typedef void *Handle;
typedef void (__stdcall *Callback)(Handle, unsigned, void *);
typedef int (__cdecl *Probe)(volatile int *);
#define EXPORT __declspec(dllexport)
#define IMPORT __declspec(dllimport)
IMPORT Handle __stdcall LoadLibraryA(const char *);
IMPORT int __stdcall FreeLibrary(Handle);
IMPORT Probe __stdcall GetProcAddress(Handle, const char *);

#pragma section(".tls", read, write)
#pragma section(".tls$ZZZ", read, write)
__declspec(allocate(".tls")) unsigned tls_start;
__declspec(allocate(".tls$ZZZ")) unsigned tls_end;
unsigned _tls_index;
#ifdef _M_IX86
// The x86 CRT normally supplies this absolute FS offset.
__asm__(".globl __tls_array\n.set __tls_array, 0x2c");
#endif
static void __stdcall notify(Handle, unsigned, void *);
static const Callback callbacks[] = {notify, 0};
const struct {
    unsigned *start, *end, *index;
    const Callback *callbacks;
    unsigned zero_fill, characteristics;
} _tls_used = {&tls_start, &tls_end, &_tls_index, callbacks, 0, 0};

// tls-test.py shortens the raw template by the second word and converts it
// into a zero-fill suffix. The nonzero marker must never reach the callback.
static __declspec(thread) volatile struct { unsigned initial, count; } state =
    {0x13579bdfu, 0xaabbccddu};
static Handle owner;
static unsigned phase;
#ifdef PEER
static volatile int *observed;
#endif

static void __stdcall notify(Handle image, unsigned reason, void *reserved) {
    (void)reserved;
    if (reason == 1) {
        if (image && phase == 0 && state.initial == 0x13579bdfu && state.count == 0) {
            owner = image;
            phase = 1;
            state.initial = 41;
        }
    }
#ifdef PEER
    if (reason == 0 && image == owner && observed && phase == 3 &&
        *observed == 1 && state.initial == 43 && state.count == 2)
        *observed = 2;
#endif
}

int __stdcall DllMain(Handle image, unsigned reason, void *reserved) {
    (void)reserved;
    if (reason == 1) {
        if (image != owner || phase != 1 || state.initial != 41 || state.count != 0)
            return 0;
        phase = 2;
        state.initial = 42;
    }
#ifdef PEER
    if (reason == 0 && observed && phase == 2 && image == owner && state.initial == 42) {
        *observed = 1;
        phase = 3;
        state.initial = 43;
    }
#endif
    return 1;
}

#ifdef PEER
EXPORT int __cdecl probe(volatile int *out) {
    if (phase != 2 || state.initial != 42) return -1;
    observed = out;
    return ++state.count;
}
#else
#ifdef DYNAMIC
static int run_peer(void) {
    volatile int detached = 0;
    Handle peer = LoadLibraryA("peer.dll");
    if (!peer || peer == owner) return 0;
    Probe probe = GetProcAddress(peer, "probe");
    if (!probe || probe(&detached) != 1 || LoadLibraryA("peer.dll") != peer ||
        !FreeLibrary(peer) || detached || probe(&detached) != 2) return 0;
    return FreeLibrary(peer) && detached == 2;
}
#endif
EXPORT char *__cdecl request(char *input, int *length) {
    static const char reply[] = "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nScript: \\0tls1\\e\r\n\r\n";
    if (*length < (int)sizeof(reply) || phase != 2 || state.initial != 42) goto fail;
    unsigned current = ++state.count;
#ifdef DYNAMIC
    if (!run_peer() || !run_peer() || state.count != current || state.initial != 42) goto fail;
#endif
    for (unsigned i = 0; i < sizeof(reply) - 1; ++i)
        input[i] = reply[i] == '1' ? (char)('0' + current) : reply[i];
    *length = sizeof(reply) - 1;
    return input;
fail:
    *length = 0;
    return input;
}
#endif
