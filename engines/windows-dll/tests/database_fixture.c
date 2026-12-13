// SDK-free guest. Only the virtual Win32 file APIs are used, never host SQLite.
typedef void *Handle;
typedef __WCHAR_TYPE__ Wide;
typedef struct {
    void *internal, *high;
    unsigned offset, offset_high;
    Handle event;
} Overlapped;
#define INVALID ((Handle)-1)
#define API(type) __declspec(dllimport) type __stdcall
API(Handle) CreateFileA(const char *, unsigned, unsigned, void *, unsigned, unsigned, Handle);
API(int) CloseHandle(Handle);
API(int) ReadFile(Handle, void *, unsigned, unsigned *, Overlapped *);
API(int) WriteFile(Handle, const void *, unsigned, unsigned *, Overlapped *);
API(int) LockFile(Handle, unsigned, unsigned, unsigned, unsigned);
API(int) UnlockFile(Handle, unsigned, unsigned, unsigned, unsigned);
API(int) LockFileEx(Handle, unsigned, unsigned, unsigned, unsigned, Overlapped *);
API(int) UnlockFileEx(Handle, unsigned, unsigned, unsigned, Overlapped *);
API(unsigned) GetLastError(void);
API(unsigned) GetFullPathNameA(const char *, unsigned, char *, char **);
API(unsigned) GetFullPathNameW(const Wide *, unsigned, Wide *, Wide **);

static const char db[] = "letters.db";
static const char journal[] = "letters.db-journal";
static const char expected[] = "C:\\Ourin\\Module\\letters.db";
static const unsigned char page[512] = {
    'S','Q','L','i','t','e',' ','f','o','r','m','a','t',' ','3',0,
    2,0,1,1, [31] = 1
};
static Overlapped marker = { .offset = 500 };
static int failed;

static Handle open_file(const char *name, unsigned mode) {
    return CreateFileA(name, 0xc0000000u, 3, 0, mode, 0, 0);
}

static int paths(void) {
    char a[64], *leaf;
    Wide w[64], *wide_leaf;
    if (GetFullPathNameA(db, 64, a, &leaf) != sizeof(expected) - 1 ||
        GetFullPathNameW(L"letters.db", 64, w, &wide_leaf) != sizeof(expected) - 1 ||
        leaf != a + sizeof(expected) - sizeof(db) ||
        wide_leaf != w + sizeof(expected) - sizeof(db)) return 0;
    for (unsigned i = 0; i < sizeof(expected); ++i)
        if (a[i] != expected[i] || w[i] != expected[i]) return 0;
    return 1;
}

static int locks(Handle file) {
    Handle peer = open_file(db, 3);
    unsigned count;
    char byte;
    if (peer == INVALID || !LockFile(file, marker.offset, 0, 1, 0) ||
        LockFileEx(peer, 3, 0, 1, 0, &marker) || GetLastError() != 33 ||
        ReadFile(peer, &byte, 1, &count, &marker) || GetLastError() != 33 ||
        !UnlockFile(file, marker.offset, 0, 1, 0) ||
        !LockFileEx(peer, 1, 0, 1, 0, &marker) ||
        WriteFile(file, "!", 1, &count, &marker) || GetLastError() != 33 ||
        !UnlockFileEx(peer, 0, 1, 0, &marker)) return 0;
    return CloseHandle(peer);
}

static char check(char command) {
    if (command == 'N')
        return open_file(db, 2) == INVALID && open_file(journal, 2) == INVALID ? 'Y' : 'D';
    if (!paths()) return 'P';
    if (open_file("other.db", 2) != INVALID || open_file("letters.db-wal", 2) != INVALID ||
        open_file("letters.db-shm", 2) != INVALID) return 'D';
    Handle file = open_file(expected, command == 'W' ? 2 : 3);
    if (file == INVALID) return 'O';
    unsigned count;
    char value = '1';
    if (command == 'W') {
        if (!WriteFile(file, page, sizeof(page), &count, 0) || count != sizeof(page)) return 'B';
    } else {
        if (!ReadFile(file, &value, 1, &count, &marker) || count != 1) return 'R';
        if (command == 'R') return CloseHandle(file) ? value : 'C';
        if (value != '1') return 'V';
        value++;
    }
    if (!locks(file)) return 'L';
    if (!WriteFile(file, &value, 1, &count, &marker) || count != 1) return 'M';
    if (command != 'H' && !CloseHandle(file)) return 'C';
    if (command == 'J') {
        Handle pending = open_file(journal, 2);
        if (pending == INVALID || !WriteFile(pending, "x", 1, &count, 0) ||
            count != 1 || !CloseHandle(pending)) return 'J';
    }
    failed = command == 'F';
    return 'Y';
}

__declspec(dllexport) char *__cdecl request(char *buf, int *len) {
    if (*len == 1) buf[0] = check(buf[0]);
    return buf;
}

__declspec(dllexport) int __cdecl unload(void) { return !failed; }
