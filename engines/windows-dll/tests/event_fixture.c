// SDK-free guest only. All checks execute inside the ODL1 virtual machine.
typedef void *Handle;
#define API(type) __declspec(dllimport) type __stdcall
API(Handle) CreateEventA(void *, int, int, const char *);
API(Handle) CreateEventW(void *, int, int, const __WCHAR_TYPE__ *);
API(int) SetEvent(Handle);
API(int) ResetEvent(Handle);
API(unsigned) WaitForSingleObject(Handle, unsigned);
API(int) CloseHandle(Handle);
API(unsigned) GetLastError(void);
API(Handle) CreateSemaphoreA(void *, int, int, const char *);
API(Handle) CreateSemaphoreW(void *, int, int, const __WCHAR_TYPE__ *);
API(int) ReleaseSemaphore(Handle, int, int *);
API(unsigned) WaitForSingleObjectEx(Handle, unsigned, int);
API(Handle) GetCurrentProcess(void);
API(Handle) GetCurrentThread(void);
API(int) GetThreadPriority(Handle);
API(int) DuplicateHandle(Handle, Handle, Handle, Handle *, unsigned, int, unsigned);
API(int) GetHandleInformation(Handle, unsigned *);
API(int) AllocConsole(void);
API(int) FreeConsole(void);
API(Handle) AddVectoredExceptionHandler(unsigned, void *);
typedef struct {
    unsigned short arch, reserved;
    unsigned page;
    __SIZE_TYPE__ low, high, mask;
    unsigned cpus, kind, granularity;
    unsigned short level, revision;
} SystemInfo;
API(void) GetSystemInfo(SystemInfo *);
#define INFINITE 0xffffffffu
#define TIMEOUT 258u
#define FAILED 0xffffffffu

static int check(void) {
    Handle a = CreateEventA(0, 0, 1, 0), b = CreateEventW(0, 1, 0, 0);
    if (!a || !b || a == b || WaitForSingleObject(a, INFINITE) ||
        WaitForSingleObject(a, 0) != TIMEOUT || !SetEvent(a) || !SetEvent(a) ||
        WaitForSingleObject(a, 0) || WaitForSingleObject(a, 0) != TIMEOUT) return 'A';
    if (WaitForSingleObject(b, 1000000) != TIMEOUT || !SetEvent(b) ||
        WaitForSingleObject(b, 0) || WaitForSingleObject(b, 0) || !ResetEvent(b) ||
        WaitForSingleObject(b, INFINITE) != FAILED || GetLastError() != 50) return 'B';
    if (!CloseHandle(a) || CloseHandle(a) || GetLastError() != 6 ||
        SetEvent(a) || ResetEvent(a) || WaitForSingleObject(a, 0) != FAILED ||
        GetLastError() != 6 || !CloseHandle(b)) return 'C';

    a = CreateEventA(0, 1, 0, "One");
    b = CreateEventW(0, 0, 1, L"Local\\One");
    if (!a || !b || a == b || GetLastError() != 183 || WaitForSingleObject(b, 0) != TIMEOUT ||
        !SetEvent(b) || WaitForSingleObject(a, 0) || !CloseHandle(b) ||
        WaitForSingleObject(a, 0)) return 'D';
    b = CreateEventA(0, 0, 0, "one");
    if (!b || WaitForSingleObject(b, 0) != TIMEOUT || !CloseHandle(a) || !CloseHandle(b)) return 'E';
    a = CreateEventA(0, 0, 0, "One");
    if (!a || GetLastError() == 183 || WaitForSingleObject(a, 0) != TIMEOUT ||
        !CloseHandle(a) || CreateEventA(0, 0, 0, "Global\\One") ||
        CreateEventA(&a, 0, 0, 0)) return 'F';

    Handle handles[64];
    for (unsigned i = 0; i < 64; i++) {
        handles[i] = CreateEventA(0, 0, 0, 0);
        if (!handles[i]) return 'G';
    }
    if (CreateEventA(0, 0, 0, 0)) return 'H';
    for (unsigned i = 0; i < 64; i++) if (!CloseHandle(handles[i])) return 'I';
    a = CreateSemaphoreA(0, 1, 2, "Wait");
    b = CreateSemaphoreW(0, 0, 1, L"Local\\Wait");
    int old = -1;
    if (!a || !b || a == b || GetLastError() != 183 ||
        CreateEventA(0, 0, 1, "Wait") || GetLastError() != 6 || SetEvent(a) ||
        WaitForSingleObjectEx(b, 0, 0) || WaitForSingleObject(a, 0) != TIMEOUT ||
        !ReleaseSemaphore(a, 2, &old) || old != 0 || ReleaseSemaphore(b, 1, &old) ||
        GetLastError() != 298 || WaitForSingleObject(a, 0) || WaitForSingleObject(b, 0) ||
        WaitForSingleObjectEx(b, 0, 0) != TIMEOUT || WaitForSingleObjectEx(a, 0, 1) != FAILED ||
        !CloseHandle(b) || !CloseHandle(a) || ReleaseSemaphore(a, 1, 0) ||
        CreateSemaphoreA(0, -1, 2, 0) || CreateSemaphoreA(0, 2, 1, 0)) return 'J';
    Handle process = GetCurrentProcess(), thread = GetCurrentThread(), copy = 0;
    unsigned flags = 99;
    if (!DuplicateHandle(process, thread, process, &copy, 0, 0, 2) ||
        copy == thread || !copy || !GetHandleInformation(copy, &flags) || flags ||
        GetThreadPriority(copy) || DuplicateHandle(process, copy, 0, &a, 0, 0, 2) ||
        DuplicateHandle(process, copy, process, &a, 0, 1, 2) ||
        !CloseHandle(copy) || GetHandleInformation(copy, &flags)) return 'K';
    SystemInfo info;
    GetSystemInfo(&info);
    if (info.arch != (sizeof(void*) == 8 ? 9 : 0) || info.cpus != 1 || info.page != 4096 ||
        info.low != 65536 || info.mask != 1 || info.granularity != 65536 ||
        info.high <= info.low || info.revision != 0 || info.reserved) return 'L';
    if (AllocConsole() || FreeConsole() || AddVectoredExceptionHandler(0, 0)) return 'M';
    return 'Y';
}

__declspec(dllexport) char *__cdecl request(char *buf, int *len) {
    if (*len == 1) buf[0] = (char)check();
    return buf;
}
