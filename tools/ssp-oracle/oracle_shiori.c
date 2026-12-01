/*
 * oracle_shiori.dll — SSP が送る SHIORI 要求をすべて記録し、指定された応答を返す検証用の栞。
 *
 * - 要求と応答は C:\oracle\shiori_log.txt に追記する。
 *     =====REQ <seq> <tick>=====\r\n<要求の生バイト列>
 *     =====RES <seq>=====\r\n<応答の生バイト列>
 * - C:\oracle\respond\<ID>.txt があれば、その内容をそのまま応答として返す（ファイルは残す）。
 *   無ければ 204 No Content を返す。
 * - ID が無い要求（SHIORI/2.x 形式など）も同様に 204 を返す。
 */
#include <windows.h>
#include <stdio.h>
#include <string.h>

static const char *LOG_PATH = "C:\\oracle\\shiori_log.txt";
static const char *RESPOND_DIR = "C:\\oracle\\respond\\";
static long g_seq = 0;

static void append_log(const char *tag, long seq, const char *data, long len) {
    FILE *f = fopen(LOG_PATH, "ab");
    if (!f) return;
    if (strcmp(tag, "REQ") == 0) {
        fprintf(f, "=====REQ %ld %lu=====\r\n", seq, (unsigned long)GetTickCount());
    } else {
        fprintf(f, "=====%s %ld=====\r\n", tag, seq);
    }
    if (data && len > 0) fwrite(data, 1, len, f);
    fprintf(f, "\r\n");
    fclose(f);
}

__declspec(dllexport) BOOL __cdecl load(HGLOBAL h, long len) {
    append_log("LOAD", 0, (const char *)h, len);
    GlobalFree(h);
    return TRUE;
}

__declspec(dllexport) BOOL __cdecl unload(void) {
    append_log("UNLOAD", 0, NULL, 0);
    return TRUE;
}

static void find_id(const char *req, long len, char *id, size_t cap) {
    id[0] = 0;
    const char *p = req;
    const char *end = req + len;
    while (p < end) {
        const char *eol = p;
        while (eol < end && *eol != '\r' && *eol != '\n') eol++;
        if (eol - p > 4 && strncmp(p, "ID: ", 4) == 0) {
            size_t n = (size_t)(eol - p - 4);
            if (n >= cap) n = cap - 1;
            memcpy(id, p + 4, n);
            id[n] = 0;
            /* ファイル名に使えない文字は '_' に置き換える */
            for (size_t i = 0; i < n; i++) {
                char c = id[i];
                if (c == '\\' || c == '/' || c == ':' || c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|')
                    id[i] = '_';
            }
            return;
        }
        while (eol < end && (*eol == '\r' || *eol == '\n')) eol++;
        p = eol;
    }
}

__declspec(dllexport) HGLOBAL __cdecl request(HGLOBAL h, long *len) {
    long seq = ++g_seq;
    long reqlen = *len;
    char *req = (char *)h;
    append_log("REQ", seq, req, reqlen);

    char id[256];
    find_id(req, reqlen, id, sizeof id);
    GlobalFree(h);

    char *body = NULL;
    long bodylen = 0;
    if (id[0]) {
        char path[MAX_PATH];
        snprintf(path, sizeof path, "%s%s.txt", RESPOND_DIR, id);
        FILE *f = fopen(path, "rb");
        if (f) {
            fseek(f, 0, SEEK_END);
            bodylen = ftell(f);
            fseek(f, 0, SEEK_SET);
            body = (char *)malloc(bodylen + 1);
            if (fread(body, 1, bodylen, f) != (size_t)bodylen) bodylen = 0;
            fclose(f);
        }
    }
    static const char *def = "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\nSender: oracle\r\n\r\n";
    if (!body || bodylen == 0) {
        free(body);
        bodylen = (long)strlen(def);
        body = (char *)malloc(bodylen + 1);
        memcpy(body, def, bodylen);
    }
    HGLOBAL out = GlobalAlloc(GMEM_FIXED, bodylen);
    memcpy(out, body, bodylen);
    append_log("RES", seq, body, bodylen);
    free(body);
    *len = bodylen;
    return out;
}
