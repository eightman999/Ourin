/*
 * shiori_probe.exe — 公式の Windows 用 SHIORI DLL を読み込み、要求を順に送って応答を記録する。
 *
 * CrossOver / Wine 上で実行し、SSP と同じ DLL が返す値を Ourin のテストの正解データにする。
 *
 * 使い方:
 *   shiori_probe.exe <dll> <ghost_master_dir> <requests> <responses>
 *
 * <requests> は SHIORI 要求を連結したファイル。各要求は空行（CRLF CRLF）で終わる。
 * <responses> には、要求ごとに "=====RESPONSE n=====\r\n" と応答の生バイト列を書く。
 * load の成否は "=====LOAD ok|fail=====" として先頭に書く。
 */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef BOOL (__cdecl *load_fn)(HGLOBAL, long);
typedef HGLOBAL (__cdecl *request_fn)(HGLOBAL, long *);
typedef BOOL (__cdecl *unload_fn)(void);

static char *read_all(const char *path, long *size) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *buf = (char *)malloc(n + 1);
    if (fread(buf, 1, n, f) != (size_t)n) { fclose(f); free(buf); return NULL; }
    buf[n] = 0;
    fclose(f);
    *size = n;
    return buf;
}

int main(int argc, char **argv) {
    if (argc != 5) {
        fprintf(stderr, "usage: shiori_probe <dll> <ghost_master_dir> <requests> <responses>\n");
        return 2;
    }
    HMODULE mod = LoadLibraryA(argv[1]);
    if (!mod) { fprintf(stderr, "LoadLibrary failed: %lu\n", GetLastError()); return 3; }
    load_fn load = (load_fn)GetProcAddress(mod, "load");
    request_fn request = (request_fn)GetProcAddress(mod, "request");
    unload_fn unload = (unload_fn)GetProcAddress(mod, "unload");
    if (!load || !request || !unload) { fprintf(stderr, "missing SHIORI exports\n"); return 4; }

    FILE *out = fopen(argv[4], "wb");
    if (!out) { fprintf(stderr, "cannot open output\n"); return 5; }

    /* load にはゴーストの master ディレクトリ（末尾 \ 付き）を渡す。DLL 側が GlobalFree する。 */
    char dir[MAX_PATH * 2];
    snprintf(dir, sizeof dir, "%s", argv[2]);
    size_t dl = strlen(dir);
    if (dl && dir[dl - 1] != '\\') { dir[dl++] = '\\'; dir[dl] = 0; }
    HGLOBAL hdir = GlobalAlloc(GMEM_FIXED, dl + 1);
    memcpy(hdir, dir, dl + 1);
    BOOL ok = load(hdir, (long)dl);
    fprintf(out, "=====LOAD %s=====\r\n", ok ? "ok" : "fail");
    fflush(out);

    long total = 0;
    char *all = read_all(argv[3], &total);
    if (!all) { fprintf(stderr, "cannot read requests\n"); return 6; }

    long pos = 0;
    int index = 0;
    while (pos < total) {
        char *end = strstr(all + pos, "\r\n\r\n");
        if (!end) break;
        long len = (long)(end - (all + pos)) + 4;
        HGLOBAL hreq = GlobalAlloc(GMEM_FIXED, len);
        memcpy(hreq, all + pos, len);
        long rlen = len;
        HGLOBAL hres = request(hreq, &rlen);
        fprintf(out, "=====RESPONSE %d=====\r\n", index);
        if (hres) {
            fwrite(hres, 1, rlen, out);
            GlobalFree(hres);
        }
        fprintf(out, "\r\n");
        fflush(out);
        pos += len;
        index++;
    }
    unload();
    fprintf(out, "=====UNLOAD=====\r\n");
    fclose(out);
    FreeLibrary(mod);
    return 0;
}
