// Compiled only for the opt-in integration test. Accept all three UKADOC wire formats.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <string.h>

static unsigned count;
static BOOL version_seen;
static BOOL moved;
#ifdef OURIN_MULTI_ONLY
#define API static
#else
#define API __declspec(dllexport)
#endif
static HGLOBAL respond(const char *s, long *length) {
    *length = (long)strlen(s);
    HGLOBAL result = GlobalAlloc(GMEM_FIXED, *length);
    if (result) memcpy(result, s, *length);
    return result;
}

#ifndef OURIN_REQUEST_ONLY
API BOOL __cdecl loadu(HGLOBAL path, long length) {
    BOOL ok = length > 3 && ((char *)path)[length - 1] == '\\';
    if (ok && strstr((char *)path, "\\firstload\\")) {
        HANDLE state = CreateFileW(L"values.dat", GENERIC_WRITE, 0, NULL, CREATE_NEW, 0, NULL);
        if (state != INVALID_HANDLE_VALUE) {
            DWORD bytes;
            WriteFile(state, "init", 4, &bytes, NULL);
            CloseHandle(state);
            ok = FALSE;
        }
    }
    GlobalFree(path);
    return ok;
}
#ifndef OURIN_MULTI_ONLY
__declspec(dllexport) BOOL __cdecl load(HGLOBAL path, long length) {
    (void)length;
    GlobalFree(path);
    return FALSE; // loadu must take precedence
}
#endif
#endif
API HGLOBAL __cdecl request(HGLOBAL request, long *length) {
    const char *s = (const char *)request;
    const char *response = NULL;
    if (strstr(s, "ID: OnTimeout\r\n")) Sleep(10000);
    if (strstr(s, "ID: OnExit\r\n")) ExitProcess(23);
    if (strstr(s, "ID: OnBadLength\r\n")) {
        GlobalFree(request);
        *length = 90000000;
        return GlobalAlloc(GMEM_FIXED, 1);
    }
    if (strstr(s, "GET Version SHIORI/2.0")) {
        response = "SHIORI/3.0 400 Bad Request\r\n\r\n";
    } else if (strstr(s, "GET Sentence SHIORI/2.2") && strstr(s, "Event: OnBoot\r\n")) {
        response = "SHIORI/2.2 200 OK\r\nSentence: legacy\r\n\r\n";
    } else if (strstr(s, "ID: OnInitialize\r\n")) {
        response = "SHIORI/3.0 200 OK\r\nValueNotify: \\![gamepad,keyassign,w,A]\r\n\r\n";
    } else if (strstr(s, "ID: OnFirstBoot\r\n") ||
               (strstr(s, "ID: OnBoot\r\n") && strstr(s, "Reference0: master"))) {
        response = "SHIORI/3.0 200 OK\r\nValue: \\0\\s[0]\\_q\\![move,--X=8,--base=me,--time=50,--event=step]ready\\e\r\n\r\n";
    } else if (strstr(s, "ID: OnMoveComplete\r\n") && strstr(s, "Reference0: step\r\n") &&
               strstr(s, "Reference2: complete\r\n")) {
        moved = TRUE;
        response = "SHIORI/3.0 204 No Content\r\n\r\n";
    } else if (moved && strstr(s, "ID: OnGamepadButtonDown\r\n") && strstr(s, "Reference0: 4\r\n") &&
               strstr(s, "Reference1: A\r\n") && strstr(s, "Reference2: keyboard\r\n")) {
        response = "SHIORI/3.0 200 OK\r\nValue: \\0\\_qpressed\\e\r\n\r\n";
    } else if (strstr(s, "GET SHIORI/3.0") && strstr(s, "ID: OnBoot\r\n")) {
        response = count++ ? "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: second\r\n\r\n"
                           : "SHIORI/3.0 200 OK\r\nCharset: Shift_JIS\r\nValue: \x82\xa0\r\n\r\n";
    } else if (strstr(s, "SHIORI/3.")) {
        response = "SHIORI/3.0 204 No Content\r\n\r\n";
    } else if (strstr(s, "PLUGIN/2.0\r\n")) {
        if (strstr(s, "ID: OnMenuExec\r\n"))
            response = "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nScript: \\0menu\\e\r\n\r\n";
        else response = "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nValue: fixture\r\n\r\n";
    } else if (strstr(s, "GET Version SAORI/1.0")) {
        response = version_seen ? "SAORI/1.0 400 Bad Request\r\n\r\n" : "SAORI/1.0 200 OK\r\n\r\n";
        version_seen = TRUE;
    } else if (version_seen && strstr(s, "EXECUTE SAORI/1.0") && strstr(s, "Argument0: test\r\n")) {
        response = "SAORI/1.0 200 OK\r\nResult: echoed\r\n\r\n";
    }
    if (!response) return request; // binary frame round trip (also exercises embedded NULs)
    GlobalFree(request);
    return respond(response, length);
}
#ifdef OURIN_MULTI_ONLY
__declspec(dllexport) long __cdecl multi_loadu(HGLOBAL path, long n) {
    return loadu(path, n) ? 37 : -1;
}
__declspec(dllexport) HGLOBAL __cdecl multi_request(long id, HGLOBAL packet, long *n) {
    if (id != 37) ExitProcess(24);
    return request(packet, n);
}
__declspec(dllexport) BOOL __cdecl multi_unload(long id) { return id == 37; }
#elif !defined(OURIN_REQUEST_ONLY)
__declspec(dllexport) BOOL __cdecl unload(void) { return TRUE; }
#endif
