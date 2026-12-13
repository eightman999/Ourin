// SDK-free synthetic guest. All pointers, callbacks and handles remain in the VM.
typedef struct { int left, top, right, bottom; } Rect;
typedef struct { unsigned size; Rect screen, work; unsigned flags; } Info;
typedef struct { Info base; char name[32]; } InfoA;
typedef struct { Info base; __WCHAR_TYPE__ name[32]; } InfoW;
typedef int (__stdcall *Callback)(void *, void *, Rect *, void *);
#define IMPORT __declspec(dllimport) int __stdcall
IMPORT EnumDisplayMonitors(void *, const Rect *, Callback, void *);
IMPORT GetMonitorInfoA(void *, Info *);
IMPORT GetMonitorInfoW(void *, Info *);
IMPORT GetSystemMetrics(int);
IMPORT EqualRect(const Rect *, const Rect *);

static int calls;
static int __stdcall inspect(void *monitor, void *dc, Rect *rect, void *data) {
    ++calls;
    if (dc || !monitor || !rect || rect->left || rect->top ||
        rect->right != 1920 || rect->bottom != 1080) return 0;
    int *out = data;
    Info base;
    base.size = sizeof(base);
    if (!GetMonitorInfoA(monitor, &base) || base.flags != 1 ||
        !EqualRect(rect, &base.screen) || !EqualRect(rect, &base.work)) return 0;
    InfoA ansi;
    InfoW wide;
    ansi.base.size = sizeof(ansi);
    wide.base.size = sizeof(wide);
    if (GetMonitorInfoW(monitor, &ansi.base) || GetMonitorInfoA(monitor, &wide.base) ||
        GetMonitorInfoA(0, &base) || !GetMonitorInfoA(monitor, &ansi.base) ||
        !GetMonitorInfoW(monitor, &wide.base)) return 0;
    const char *name = "\\\\.\\DISPLAY1";
    for (unsigned i = 0; i <= 12; ++i)
        if (ansi.name[i] != name[i] || wide.name[i] != name[i]) return 0;
    *out = 42;
    return 1;
}

static int __stdcall stop(void *monitor, void *dc, Rect *rect, void *data) {
    (void)monitor; (void)dc; (void)rect;
    ++calls;
    return data ? EnumDisplayMonitors(0, 0, stop, 0) : 0;
}

static int check(void) {
    int out = 0;
    const Rect partial = {-10, -10, 1, 1}, outside = {1920, 0, 1921, 1080};
    calls = 0;
    if (GetSystemMetrics(80) != 1 || GetSystemMetrics(0) != 1920 ||
        GetSystemMetrics(79) != 1080 || GetSystemMetrics(76) != 0) return 0;
    if (EnumDisplayMonitors(&out, 0, inspect, &out) || EnumDisplayMonitors(0, 0, 0, 0) ||
        !EnumDisplayMonitors(0, &outside, inspect, &out) || calls) return 0;
    if (!EnumDisplayMonitors(0, &partial, inspect, &out) || out != 42 || calls != 1) return 0;
    if (EnumDisplayMonitors(0, 0, stop, 0) || calls != 2) return 0;
    out = 0;
    return EnumDisplayMonitors(0, 0, inspect, &out) && calls == 3 && out == 42;
}

__declspec(dllexport) char *__cdecl request(char *buf, int *len) {
    if (*len == 1) {
        if (*buf == 'R') EnumDisplayMonitors(0, 0, stop, buf);
        if (*buf == 'P') EnumDisplayMonitors(0, (const Rect *)1, stop, 0);
        *buf = check() ? 'Y' : 'N';
    }
    return buf;
}
