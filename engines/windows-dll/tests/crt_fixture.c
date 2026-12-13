// SDK-free, no CRT startup. Only test the guest's cdecl MSVCRT imports.
typedef __SIZE_TYPE__ size_t;
#define CRT(t) __declspec(dllimport) t __cdecl
CRT(void *) malloc(size_t);
CRT(void *) calloc(size_t, size_t);
CRT(void *) realloc(void *, size_t);
CRT(void) free(void *);
CRT(char *) _strdup(const char *);
CRT(size_t) strlen(const char *);
CRT(size_t) wcslen(const unsigned short *);
CRT(char *) strchr(const char *, int);
CRT(char *) strrchr(const char *, int);
CRT(int) strcmp(const char *, const char *);
CRT(int) strncmp(const char *, const char *, size_t);
CRT(char *) strstr(const char *, const char *);
CRT(void *) memcpy(void *, const void *, size_t);
CRT(void *) memmove(void *, const void *, size_t);
CRT(int) memcmp(const void *, const void *, size_t);
CRT(void *) memchr(const void *, int, size_t);
CRT(void *) memset(void *, int, size_t);
CRT(int) atoi(const char *);
CRT(int) ourin_unsupported_crt(void);
CRT(int *) _errno(void);
CRT(void) _lock(int);
CRT(void) _unlock(int);
CRT(int) system(const char *);
CRT(char *) getenv(const char *);
CRT(int) fflush(void *);
CRT(int) freopen_s(void **, const char *, const char *, void *);
CRT(char *) setlocale(int, const char *);
CRT(size_t) mbstowcs(unsigned short *, const char *, size_t);
CRT(size_t) _msize(const void *);
CRT(char *) strtok(char *, const char *);
CRT(int) strcoll(const char *, const char *);
CRT(size_t) strxfrm(char *, const char *, size_t);
CRT(size_t) strcspn(const char *, const char *);
CRT(size_t) time(size_t *);
CRT(const int *) localtime(const size_t *);
typedef void (__cdecl *Init)(void);
typedef int (__cdecl *CheckedInit)(void);
CRT(void) _initterm(const Init *, const Init *);
CRT(int) _initterm_e(const CheckedInit *, const CheckedInit *);
static int phase;
static void first(void) { phase = phase * 10 + 1; }
static void second(void) { phase = phase * 10 + 2; }
static int fail_init(void) { return 7; }
static int must_skip(void) { phase = -1; return 0; }
static const Init init[] = { first, 0, second };
static const CheckedInit checks[] = { 0, fail_init, must_skip };

static char check(void) {
    static const char raw[] = "a\x82\xa0\xFF\xE3\x81\x82" "a\0z";
    static const unsigned short wide[] = {0x3042, 0xD83C, 0xDF38, 0xDC00, 0};
    if (strlen(raw) != 8 || wcslen(wide) != 4) return 'A';
    if (strchr(raw, 0x182) != raw+1 || strrchr(raw, 0x82) != raw+6 ||
        strrchr(raw, 0) != raw+8 || strchr(raw, 0) != raw+8 ||
        strchr(raw, 'z') || strrchr(raw, 'z')) return 'B';
    if (strcmp("\xFF", "x") <= 0 || strcmp("x", "xy") >= 0 ||
        strncmp("ab", "ac", 1) || strncmp("ab", "ac", 2) >= 0 ||
        strncmp("ab\0X", "ab\0Y", 4) || strncmp(raw, "", 0)) return 'C';
    static const char runs[] = "ababababac";
    if (strstr(raw, "\xa0\xff") != raw+2 || strstr(raw, "") != raw ||
        strstr(raw, "z") || strstr(runs, "ababac") != runs+4) return 'D';
    char *copy = _strdup(raw);
    if (!copy || copy == raw || strcmp(copy, raw)) return 'E';
    free(copy);
    char *p = malloc(16);
    if (!p || memcpy(p, raw, sizeof(raw)) != p || memcmp(p, raw, sizeof(raw)) ||
        memcmp("\xFF", "x", 1) <= 0 || memcmp("x", "\xFF", 1) >= 0 ||
        memchr(p, 'z', 9) || memchr(p, 'z', 10) != p+9) return 'F';
    if (memmove(p+2, p, 10) != p+2 || memcmp(p+2, raw, 10) ||
        memmove(p, p+2, 10) != p || memcmp(p, raw, 10)) return 'G';
    p = realloc(p, 48);
    if (!p || memcmp(p, raw, 10) || memset(p, 0x161, 48) != p || p[47] != 'a') return 'H';
    p = realloc(p, 5);
    if (!p || memcmp(p, "aaaaa", 5) || realloc(p, (size_t)-1) || p[4] != 'a' ||
        realloc(p, 0)) return 'I';
    p = realloc(0, 4);
    if (!p) return 'J';
    free(p);
    free(0);
    p = calloc(3, 9);
    if (!p || calloc((size_t)-1, 2) || malloc((size_t)-1)) return 'K';
    for (int i = 0; i < 27; ++i) if (p[i]) return 'L';
    free(p);
    if (atoi(" \t\r\n-2147483648tail") != (-2147483647 - 1) ||
        atoi("+2147483647") != 2147483647 || atoi("x2")) return 'M';
    phase = 0;
    _initterm(init, init+3);
    if (_initterm_e(checks, checks+3) != 7 || phase != 12) return 'N';
    _lock(3); _lock(3); _unlock(3); _unlock(3);
    void *file = (void *)1;
    if (getenv("PATH") || system(0) || *_errno() != 2 || system(" ") != -1 ||
        !freopen_s(&file, "CONOUT$", "w+", 0) || file || *_errno() != 13 ||
        fflush(0) || fflush((void *)1) != -1 || *_errno() != 9) return 'O';
    char tokens[] = ",alpha;;beta,";
    if (strcmp(strtok(tokens, ",;"), "alpha") ||
        strcmp(strtok(0, ",;"), "beta") || strtok(0, ",;") || strtok(0, ":")) return 'P';
    char x[8];
    if (strcoll("a", "b") >= 0 || strxfrm(0, "abc", 0) != 3 ||
        strxfrm(x, "abc", 8) != 3 || strcmp(x, "abc") || strcspn("abc","xc") != 2) return 'Q';
    unsigned short result[5] = {0,0,0,55,66};
    if (strcmp(setlocale(0, 0), "C") || strcmp(setlocale(0, ""), "C") ||
        mbstowcs(0,"abc",0) != 3 || mbstowcs(result,"abcd",3) != 3 ||
        result[2] != 'c' || result[3] != 55 || mbstowcs(result,"abc",5) != 3 ||
        result[3] || result[4] != 66) return 'R';
    size_t now = 0, epoch = 0;
    if (!time(&now) || !now) return 'S';
    const int *tm = localtime(&epoch);
    if (!tm || tm[0] || tm[1] || tm[2] != 9 || tm[3] != 1 || tm[4] ||
        tm[5] != 70 || tm[6] != 4 || tm[7] || tm[8]) return 'T';
    p = malloc(17);
    if (!p || _msize(p) != 17) return 'V';
    free(p);
    return 'Y';
}

__declspec(dllexport) char *__cdecl request(char *buf, int *len) {
    if (*len != 1) return buf;
    switch (*buf) {
    case '?': *buf = check(); break;
    case 'U': ourin_unsupported_crt(); break;
    case 'A': _initterm(init+2, init); break;
    case 'B': _unlock(4); break;
    case 'O': atoi("2147483648"); break;
    case 'F': free(buf + 1); break;
    case 'R': realloc(buf + 1, 5); break;
    case 'S': memset(buf, 1, (size_t)-1); break;
    case 'P': strlen((const char *)0); break;
    case 'L': {
        char *large = malloc(1048576);
        memset(large, 'a', 1048576);
        strlen(large);
        break;
    }
    }
    return buf;
}
