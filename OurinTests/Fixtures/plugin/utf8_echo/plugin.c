#define OURIN_FIXTURE_PREFIX utf8_echo_fixture_
#include "../fixture_common.h"
#include <pthread.h>

OURIN_FIXTURE_DECLARE_LIFECYCLE()

static const char *talk_receipt = "none";

// The dispatcher sends GET on its serial queue. The test reads receipts on
// the main thread and can therefore also check the number and order of calls.
static pthread_mutex_t receipt_lock = PTHREAD_MUTEX_INITIALIZER;
static char received[2048];
static size_t used;

static void record_talk(const unsigned char *buf, size_t len) {
    const char *fields[] = {"SecurityLevel", "Reference0", "Reference1", "Reference2",
                            "Reference3", "Reference4", "Reference5"};
    pthread_mutex_lock(&receipt_lock);
    for (size_t i = 0; i < sizeof(fields) / sizeof(fields[0]); ++i) {
        const unsigned char *value;
        size_t size;
        if (!ourin_fixture_find_header(buf, len, fields[i], &value, &size)
                || size + 1 >= sizeof(received) - used) break;
        if (used) received[used++] = i ? '|' : ';';
        memcpy(received + used, value, size);
        used += size;
    }
    pthread_mutex_unlock(&receipt_lock);
}

OURIN_FIXTURE_EXPORT const unsigned char *OURIN_FIXTURE_SYMBOL(request)(
    const unsigned char *buf,
    size_t len,
    size_t *out_len
) {
    if (ourin_fixture_header_equals_ascii(buf, len, "ID", "OnOtherGhostTalk")) {
        if (len >= 4 && !memcmp(buf, "GET ", 4)) {
            record_talk(buf, len);
            return ourin_fixture_static_response("PLUGIN/2.0 204 No Content\r\n\r\n", out_len);
        }
        const char *start = "NOTIFY PLUGIN/2.0\r\n";
        const unsigned char *unused;
        size_t ignored;
        int common = len >= strlen(start) + 4 && !memcmp(buf, start, strlen(start))
            && !memcmp(buf + len - 4, "\r\n\r\n", 4)
            && ourin_fixture_header_equals_ascii(buf, len, "Sender", "")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference0", "Guest")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference4", "\\0hello\\e")
            && !ourin_fixture_find_header(buf, len, "Reference6", &unused, &ignored);
        int brief = common
            && ourin_fixture_header_equals_ascii(buf, len, "Reference1", "")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference2", "")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference3", "")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference5", "");
        int full = common
            && ourin_fixture_header_equals_ascii(buf, len, "Reference1", "Sakura")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference2", "communicate")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference3", "OnCommunicate")
            && ourin_fixture_header_equals_ascii(buf, len, "Reference5", "a\001\001b");
        talk_receipt = brief ? "brief" : (full ? "full" : "bad-frame");
        return ourin_fixture_static_response("PLUGIN/2.0 204 No Content\r\n\r\n", out_len);
    }
    if (ourin_fixture_header_equals_ascii(buf, len, "ID", "OnReadTalkHistory")) {
        pthread_mutex_lock(&receipt_lock);
        const unsigned char *response = ourin_fixture_response_with_value(
            "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nValue: ",
            (const unsigned char *)received, used, "\r\n\r\n", out_len);
        pthread_mutex_unlock(&receipt_lock);
        return response;
    }
    if (ourin_fixture_header_equals_ascii(buf, len, "ID", "OnReadTalkReceipt")) {
        const unsigned char *unused;
        size_t ignored;
        if (len < 4 || memcmp(buf + len - 4, "\r\n\r\n", 4) ||
            ourin_fixture_find_header(buf, len, "Sender", &unused, &ignored)) {
            return ourin_fixture_static_response("PLUGIN/2.0 400 Bad Request\r\n\r\n", out_len);
        }
        return ourin_fixture_response_with_value("PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nValue: ",
            (const unsigned char *)talk_receipt, strlen(talk_receipt), "\r\n\r\n", out_len);
    }
    if (ourin_fixture_header_equals_ascii(buf, len, "ID", "version")) {
        return ourin_fixture_static_response(
            "PLUGIN/2.0M 200 OK\r\n"
            "Charset: UTF-8\r\n"
            "Value: UTF8EchoFixture 1.0\r\n"
            "\r\n",
            out_len
        );
    }

    if (ourin_fixture_header_equals_ascii(buf, len, "ID", "OnUTF8Echo")) {
        const unsigned char *value = NULL;
        size_t value_len = 0;
        if (!ourin_fixture_find_header(buf, len, "Reference0", &value, &value_len)) {
            return ourin_fixture_static_response(
                "PLUGIN/2.0M 400 Bad Request\r\n"
                "Charset: UTF-8\r\n"
                "\r\n",
                out_len
            );
        }
        return ourin_fixture_response_with_value(
            "PLUGIN/2.0M 200 OK\r\n"
            "Charset: UTF-8\r\n"
            "Value: ",
            value,
            value_len,
            "\r\nX-Fixture: utf8_echo\r\n\r\n",
            out_len
        );
    }

    return ourin_fixture_static_response(
        "PLUGIN/2.0M 501 Not Implemented\r\n"
        "Charset: UTF-8\r\n"
        "\r\n",
        out_len
    );
}
