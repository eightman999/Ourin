// No window or callback can be supplied by the fixture.
typedef __WCHAR_TYPE__ Wide;
#define IMPORT __declspec(dllimport) int __stdcall
typedef struct {
    unsigned size;
    void *owner, *module, *text, *title;
    unsigned style;
    void *icon, *help, *callback;
    unsigned language;
} Box;
_Static_assert(sizeof(Box) == (sizeof(void *) == 8 ? 80 : 40), "MSGBOXPARAMS");
extern char __ImageBase;
IMPORT LoadStringW(void *, unsigned, Wide *, int);
IMPORT LoadStringA(void *, unsigned, char *, int);
IMPORT MessageBoxIndirectA(const Box *);
IMPORT MessageBoxIndirectW(const Box *);

__declspec(dllexport) char *__cdecl request(char *buf, int *len) {
    if (*len != 1) return buf;
    void *module = &__ImageBase;
    Wide w[4] = {1, 2, 3, 4};
    char a[8];
    int ok = 0;
    switch (*buf) {
        case 'L': {
            const Wide *pointer = 0;
            ok = LoadStringW(module, 15, w, 4) == 2 && w[0] == L'桜' && w[1] == L'鈴' && w[2] == 0 &&
                 LoadStringW(module, 16, w, 2) == 1 && w[0] == L'質' && w[1] == 0 &&
                 LoadStringW(module, 32, (Wide *)&pointer, 0) == 2 &&
                 pointer && pointer[0] == L'末' && pointer[1] == L'尾' &&
                 LoadStringW(module, 18, w, 4) == 0 && LoadStringW(module, 3200, w, 4) == 0;
            break;
        }
        case 'S':
            ok = LoadStringA(module, 31, a, 8) == 4 && a[0] == 'A' && (unsigned char)a[1] == 0x95 &&
                 a[2] == 0x5c && a[3] == 'Z' && a[4] == 0 &&
                 LoadStringA(module, 31, a, 3) == 1 && a[0] == 'A' && a[1] == 0 &&
                 LoadStringA(module, 31, a, 0) == 0 && LoadStringA(buf, 31, a, 8) == 0;
            break;
        case 'P':
            LoadStringW(module, 15, (Wide *)1, 4);
            break;
        default: {
            static Box box;
            box.size = sizeof(Box);
            box.module = *buf == 'H' ? buf : module;
            box.title = (void *)15;
            box.text = *buf == 'M' ? (void *)300 : (void *)17;
            box.style = 4;
            ok = (*buf == 'A' ? MessageBoxIndirectA(&box) : MessageBoxIndirectW(&box)) == 6;
            break;
        }
    }
    *buf = ok ? 'Y' : 'N';
    return buf;
}
