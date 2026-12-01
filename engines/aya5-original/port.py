"""Modernize the byte-preserving 2005 POSIX source without editing dictionaries."""

from pathlib import Path
import re


def edit(root: Path, filename: str, old: bytes, new: bytes, count: int = 1) -> None:
    path = root / filename
    source = path.read_bytes()
    if source.count(old) != count:
        raise ValueError(f"Unexpected port context in {filename}: {old[:50]!r}")
    path.write_bytes(source.replace(old, new))


def apply(root: Path) -> None:
    # These sources contain CP932 and EUC-JP comments. Keep all character data
    # byte-for-byte and normalize only line endings so patch anchors are stable.
    for path in root.iterdir():
        if path.suffix in {".cpp", ".h"} or path.name == "makefile.posix":
            path.write_bytes(path.read_bytes().replace(b"\r\n", b"\n"))

    qualified = {
        "basis.h": (b"CBasis::CreateWordMatch",),
        "cell.h": (b"CSerial::CSerial", b"CSerial::~CSerial", b"CCell::CCell"),
        "variable.h": (b"CVariable::CVariable",),
        "parser0.h": (b"CDefine::CDefine", b"CDefine::~CDefine"),
        "parser1.h": (b"CParser1::CheckExecutionCode1",),
    }
    for filename, names in qualified.items():
        path = root / filename
        source = path.read_bytes()
        for qualified_name in names:
            if qualified_name not in source:
                raise ValueError(f"Missing qualified member in {filename}")
            source = source.replace(qualified_name, qualified_name.split(b"::", 1)[1])
        path.write_bytes(source)

    # C++11 introduced std::function; old sources import namespace std.
    for filename, expected in {
        "basis.cpp": 4, "function.cpp": 5, "logexcode.cpp": 3,
        "misc.cpp": 3, "parser0.cpp": 29, "parser1.cpp": 18,
    }.items():
        path = root / filename
        lines = []
        count = 0
        for line in path.read_bytes().splitlines(keepends=True):
            if not line.lstrip().startswith((b"#", b"//", b"/*")):
                line, hits = re.subn(rb"\bfunction(?=[.\[])", b"::function", line)
                count += hits
            lines.append(line)
        if count != expected:
            raise ValueError(f"Unexpected function table references in {filename}: {count}")
        path.write_bytes(b"".join(lines))

    for filename in ("strconv.cpp", "strconv.h"):
        edit(root, filename, b" throw (aya::bad_encoding_exception)", b"", count=2)

    # The bundled Mersenne Twister translation unit ends in an example CLI.
    # Retain the algorithm, but leave the executable entry to our broker.
    random_source = root / "mt19937ar.cpp"
    source = random_source.read_bytes()
    entry = b"\nint main(void)\n"
    if source.count(entry) != 1:
        raise ValueError("Missing MT19937 example entry")
    random_source.write_bytes(source.split(entry, 1)[0] + b"\n")

    # Only Boost.Regex needs to be an external dependency. C++17 owns arrays,
    # and the old lexical_cast include has no call sites.
    for filename in ("posix_utils.cpp", "sysfunc.cpp"):
        edit(root, filename, b"<boost/scoped_array.hpp>", b"<memory>")
        edit(root, filename, b"using namespace boost;\n", b"")
        edit(root, filename, b"scoped_array<char>", b"std::unique_ptr<char[]>")
    edit(root, "posix_utils.cpp", b"scoped_array<string::size_type>", b"std::unique_ptr<string::size_type[]>")
    edit(root, "wsex.cpp", b"#  include <boost/lexical_cast.hpp>\n", b"")
    edit(root, "wsex.cpp", b"using namespace boost;\n", b"")
    edit(root, "sysfunc.cpp", b"boost::reg_expression<wchar_t>", b"boost::wregex", count=5)
    edit(root, "sysfunc.cpp", b"boost::bad_expression", b"boost::regex_error", count=5)
    edit(root, "sysfunc.cpp", b"result.position(0)", b"result.position()", count=5)

    # The old search subtracted size_t lengths before checking a short DLL.
    edit(root, "posix_utils.cpp", b"    string::size_type data_len = data.length();\n",
         b"    if (data.empty()) return 0;\n"
         b"    if (data.size() > world.size()) return string::npos;\n"
         b"    string::size_type data_len = data.length();\n")

    # The POSIX request ABI owns the input on every path. The author load hook
    # index must not guard the separate unload hook.
    edit(root, "basis.cpp", b"    string istr(h, *len);\n", b"    string istr(h, *len);\n    free(h);\n")
    edit(root, "basis.cpp", b"if (IsSurpress()|| loadindex == -1)", b"if (IsSurpress() || unloadindex == -1)")

    # Avoid terminating the host if the directory cannot be opened. Keep this
    # original globally stateful runtime to one load/unload cycle per image.
    edit(root, "basis.h", b"void    SetPath(char* h, long len);", b"bool    SetPath(char* h, long len);")
    edit(root, "basis.cpp", b"void CBasis::SetPath(char* h, long len) {", b"bool CBasis::SetPath(char* h, long len) {")
    edit(root, "basis.cpp", b"    if (dh == NULL) {\n\tcerr << narrow(path) << \"is not a directory!\" << endl;\n\texit(1);\n    }",
         b"    if (dh == NULL) return false;")
    edit(root, "basis.cpp", b"    closedir(dh);\n}\n#endif",
         b"    closedir(dh);\n    return true;\n}\n#endif")
    edit(root, "aya5.cpp", b"#include \"mt19937ar.h\"\n",
         b"#include \"mt19937ar.h\"\n#ifdef POSIX\n#include <cstdlib>\n#include <cstring>\n#endif\n")
    edit(root, "aya5.cpp", b"""extern "C" int load(char* h, long len) {
	init_genrand(static_cast<unsigned long>(time(NULL)));
//    srand((unsigned)time(NULL));
    basis.SetPath(h, len);
    basis.Configure();
""" b"    \n" b"""    return 1;
}""", b"""namespace {
bool used = false;
bool active = false;
}

extern "C" int load(char* h, long len) {
    if (used || !h || len <= 0 || std::memchr(h, 0, static_cast<size_t>(len))) {
        std::free(h);
        return 0;
    }
    if (!basis.SetPath(h, len)) return 0;
    used = true;
    fundamental_init();
    basis.Configure();
    active = basis.IsRun();
    return active ? 1 : 0;
}""")
    edit(root, "aya5.cpp", b"""extern "C" int unload() {
    basis.Termination();
    return 1;
}""", b"""extern "C" int unload() {
    if (active) basis.Termination();
    active = false;
    return 1;
}""")
    edit(root, "aya5.cpp", b"""extern "C" char* request(char* h, long* len) {
    return basis.ExecuteRequest(h, len);
}""", b"""extern "C" char* request(char* h, long* len) {
    if (!active || !h || !len || *len < 0) {
        std::free(h);
        if (len) *len = 0;
        return nullptr;
    }
    return basis.ExecuteRequest(h, len);
}""")
