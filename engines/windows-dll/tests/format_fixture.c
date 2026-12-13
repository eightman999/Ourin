// Variadic USER32 entry points use cdecl even on 32-bit Windows.
typedef unsigned short wide;
__declspec(dllimport) int __cdecl wsprintfA(char *, const char *, ...);
__declspec(dllimport) int __cdecl wsprintfW(wide *, const wide *, ...);

static int same(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return *a == *b;
}

static int check(void) {
    char ansi[128];
    wide utf16[128];
    if (wsprintfA(ansi, "%04d-%s:%#x/%u%%", -7, "ok", 0x2c, 12) != 16 ||
        !same(ansi, "-007-ok:0x2c/12%")) return 'A';
    if (wsprintfA(ansi, "%hd|%hu|%08lX|%-4.2s|%c", 65535, -1, 0xABCD, "cat", 65) != 24 ||
        !same(ansi, "-1|65535|0000ABCD|ca  |A")) return 'B';
    if (wsprintfW(utf16, L"%s%02i-%hs", L"\u685c", 3, "ab") != 6 ||
        utf16[0] != 0x685c || utf16[1] != '0' || utf16[2] != '3' || utf16[3] != '-' ||
        utf16[4] != 'a' || utf16[5] != 'b' || utf16[6]) return 'C';
    if (wsprintfA(ansi, "%S", L"\u685c") != 2 || !same(ansi, "\x8D\xF7")) return 'D';
    if (wsprintfW(utf16, L"%S", ansi) != 1 || utf16[0] != 0x685c || utf16[1]) return 'E';
    return 'Y';
}

__declspec(dllexport) char *__cdecl request(char *buf, int *len) {
    static char field[1024];
    if (*len == 1) {
        if (*buf == 'L') wsprintfA(field, "%1024d", 9);
        if (*buf == 'F') wsprintfA(field, "%f", 1);
        *buf = (char)check();
    }
    return buf;
}
