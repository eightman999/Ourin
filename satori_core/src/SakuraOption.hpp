#pragma once

#include <string>
#ifdef POSIX
#include "Utilities.h"
#else
#include <mbctype.h>
#endif

namespace ourin {

// The SATORI parser operates on CP932. A trail byte can look like '\' or ']'.
// Commit the cursor only when the tag closes. Callers preserve a truncated
// suffix as text, including its opening bracket.
inline bool readSakuraOption(const char*& cursor, std::string& option) {
    if (*cursor != '[') return false;
    const char* start = cursor + 1;
    for (const char* p = start; *p;) {
        if (*p == ']') {
            option.assign(start, p - start);
            cursor = p + 1;
            return true;
        }
        if ((_ismbblead(*p) && p[1]) || (*p == '\\' && (p[1] == ']' || p[1] == '\\'))) {
            p += 2;
        } else {
            ++p;
        }
    }
    return false;
}

} // namespace ourin
