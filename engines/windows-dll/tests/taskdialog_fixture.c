// SDK-free UTF-16 probes for common-button TaskDialog calls only.
typedef const __WCHAR_TYPE__ *Wide;
#define IMPORT __declspec(dllimport) int __stdcall
#pragma pack(push, 1)
typedef struct {
    unsigned size;
    void *owner, *module;
    unsigned options, buttons;
    Wide title, icon, instruction, content;
    unsigned customCount;
    void *custom;
    int preferred;
    unsigned radios;
    void *radioButtons;
    int defaultRadio;
    Wide verification, expandText, expand, collapse, footerIcon, footer;
    void *callback, *data;
    unsigned width;
} Config;
#pragma pack(pop)
_Static_assert(sizeof(Config) == (sizeof(void *) == 8 ? 160 : 96), "TASKDIALOGCONFIG packing");
IMPORT TaskDialog(void *, void *, Wide, Wide, Wide, unsigned, Wide, int *);
IMPORT TaskDialogIndirect(const Config *, int *, int *, int *);

static Config config;
static __WCHAR_TYPE__ longText[4097];
extern char __ImageBase;
__declspec(dllexport) char *__cdecl request(char *buf, int *len) {
    if (*len != 1) return buf;
    int selected = -1;
    const char command = *buf;
    if (command == 'I' || command == 'B' || command == 'F' || command == 'R' || command == 'W'
        || (command >= 'a' && command <= 'z')) {
        int radio = -1, verified = -1;
        config.size = sizeof(Config);
        config.module = 0;
        config.options = 0;
        config.buttons = 6 | 8;
        config.title = L"桜鈴";
        config.instruction = L"質問";
        config.content = L"確認しますか？";
        if (command == 'W') {
            config.module = &__ImageBase;
            config.title = (Wide)15;
            config.instruction = (Wide)16;
            config.content = (Wide)17;
        }
        config.preferred = command == 'B' ? 8 : 7;
        config.callback = command == 'F' ? buf : 0;
        config.radios = command == 'R' ? 1 : 0;
        config.expandText = config.footer = 0;
        if (command >= 'a' && command <= 'z') {
            config.expandText = L"補足情報";
            config.footer = L"注意事項";
            if (command == 'a') config.expandText = 0;
            if (command == 'b') config.footer = 0;
            if (command == 'd') config.options = 0xc0; // expanded in footer
            if (command == 'e') {
                config.module = &__ImageBase;
                config.options = 0x80;
                config.expandText = (Wide)31;
                config.footer = (Wide)32;
            }
            if (command == 'f') config.options = 1; // hyperlinks
            if (command == 'g') config.verification = L"check";
            if (command == 'h') config.expand = L"show";
            if (command == 'i') config.collapse = L"hide";
            if (command == 'j') config.footerIcon = (Wide)0xffff;
            if (command == 'k') config.data = buf;
            if (command == 'l') config.customCount = 1;
            if (command == 'm') {
                config.module = &__ImageBase;
                config.footer = (Wide)99;
            }
            if (command == 'n') {
                for (int i = 0; i < 4096; ++i) longText[i] = 'x';
                config.expandText = config.footer = longText;
            }
            if (command == 'o') config.options = 0x40;
            if (command == 'p') config.options = 0x200; // progress bar
            if (command == 'q') config.defaultRadio = 1;
            if (command == 'r') config.radioButtons = buf;
            if (command == 's') config.custom = buf;
        }
        int hr = TaskDialogIndirect(&config, &selected, &radio, &verified);
        *buf = !hr && selected == 7 && radio == 0 && verified == 0 ? 'Y' : 'N';
    } else if (command == 'S') {
        int hr = TaskDialog(0, &__ImageBase, (Wide)15, (Wide)16, (Wide)17, 0x28, 0, &selected);
        *buf = !hr && selected == 8 ? 'Y' : 'N';
    } else {
        unsigned buttons = command == 'O' ? 0 : command == 'Q' ? 0x20 : 0x28;
        int hr = TaskDialog(0, 0, L"桜鈴", L"質問", L"確認しますか？", buttons,
                            (Wide)0xffff, command == 'O' ? 0 : command == 'P' ? (int *)1 : &selected);
        if (command == 'D') TaskDialog(0, 0, 0, 0, L"二回目", 0, 0, 0);
        if (command == 'T') *buf = hr < 0 && selected == -1 ? 'Y' : 'N';
        else *buf = !hr && (command == 'O' || selected == 8) ? 'Y' : 'N';
    }
    return buf;
}
