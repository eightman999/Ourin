#include <crt_externs.h>
#include <dirent.h>
#include <sandbox.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <filesystem>
#include <limits>
#include <optional>
#include <string>
#include <string_view>

extern "C" {
#include "EXTERN.h"
#include "perl.h"
EXTERN_C void boot_DynaLoader(pTHX_ CV* cv);
}
#undef do_open
#undef do_close

namespace {

namespace fs = std::filesystem;

void bindSystemPerlExtensions(pTHX) {
    dXSUB_SYS;
    newXS("DynaLoader::boot_DynaLoader", boot_DynaLoader, __FILE__);
}

std::optional<std::string> quotedPath(const fs::path& path) {
    std::string quoted = "\"";
    for (unsigned char byte : path.native()) {
        if (byte < 0x20 || byte == 0x7f) return std::nullopt;
        if (byte == '\\' || byte == '"') quoted += '\\';
        quoted += static_cast<char>(byte);
    }
    return quoted + '"';
}

bool enterSandbox(const fs::path& root, std::string_view port) {
    const auto quoted = quotedPath(root);
    if (!quoted) return false;
    const std::string policy =
        "(version 1) (deny default) (allow sysctl-read)"
        "(allow file-read* file-map-executable (subpath \"/usr/lib\") (subpath \"/System/Library/Perl\"))"
        "(allow file-read* (literal \"/private/etc/protocols\") (subpath \"/usr/share/i18n\"))"
        "(allow file-read* file-write* (subpath " + *quoted + "))"
        "(allow network-outbound (remote ip \"localhost:" + std::string(port) + "\"))";
    char* error = nullptr;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const auto status = sandbox_init(policy.c_str(), 0, &error);
    if (error) sandbox_free_error(error);
#pragma clang diagnostic pop
    return status == 0;
}

bool childPath(const fs::path& root, const fs::path& entry) {
    const auto relative = entry.lexically_relative(root);
    return !relative.empty() && !relative.is_absolute() && *relative.begin() != "..";
}

bool expectedFilename(std::string name) {
    std::transform(name.begin(), name.end(), name.begin(), [](unsigned char byte) { return std::tolower(byte); });
    return name == "rishu_remote.pl";
}

bool closeInheritedDescriptors() {
    auto* descriptors = opendir("/dev/fd");
    if (!descriptors) return false;
    const auto ownDescriptor = dirfd(descriptors);
    while (const auto* entry = readdir(descriptors)) {
        char* end = nullptr;
        const auto number = std::strtol(entry->d_name, &end, 10);
        if (end != entry->d_name && *end == '\0' && number > STDERR_FILENO &&
            number <= std::numeric_limits<int>::max() && number != ownDescriptor) {
            close(static_cast<int>(number));
        }
    }
    closedir(descriptors);
    return true;
}

} // namespace

int main(int argc, char** argv) {
    if (argc != 7 || std::string_view(argv[1]) != "--ghost-root" ||
        std::string_view(argv[3]) != "--script" || std::string_view(argv[5]) != "--port") {
        return 64;
    }
    const std::string port = argv[6];
    if (port.empty() || port.size() > 5 || port.find_first_not_of("0123456789") != std::string::npos) return 64;
    const auto value = std::strtoul(port.c_str(), nullptr, 10);
    if (value <= 1023 || value > 65535 || std::to_string(value) != port) return 64;

    const fs::path requestedRoot = argv[2], requestedScript = argv[4];
    if (!requestedRoot.is_absolute() || !requestedScript.is_absolute()) return 66;
    std::error_code error;
    const auto ghostRoot = fs::canonical(requestedRoot, error);
    if (error || ghostRoot.filename() != "master" || ghostRoot.parent_path().filename() != "ghost" ||
        !fs::is_directory(ghostRoot, error) || error) return 66;
    const auto script = fs::canonical(requestedScript, error);
    if (error || script != requestedScript.lexically_normal() || !childPath(ghostRoot, script) ||
        !expectedFilename(script.filename().native()) || !fs::is_regular_file(script, error) || error) {
        return 66;
    }
    // Within the ghost, the script may import its bundled PurePerl modules.
    auto moduleDirectory = script.parent_path();
    const auto library = moduleDirectory / "modules/site/5.8.0/lib";
    if (!closeInheritedDescriptors() || chdir(moduleDirectory.c_str()) != 0 ||
        !enterSandbox(ghostRoot, port)) return 77;

    // Ignore inherited PERL5OPT, PERL5LIB, and shell configuration before parsing
    // the ghost's Perl. Pass the bundled module path as a single argument.
    char locale[] = "LANG=C";
    char timezone[] = "TZ=UTC";
    auto home = "HOME=" + ghostRoot.native();
    auto temporaryDirectory = "TMPDIR=" + ghostRoot.native();
    char* cleanEnvironment[] = {locale, timezone, home.data(), temporaryDirectory.data(), nullptr};
    *_NSGetEnviron() = cleanEnvironment;

    char program[] = "ourin-rishu";
    char flag[] = "--port";
    auto includePath = "-I" + library.native();
    auto scriptPath = script.native();
    auto portArgument = port;
    char* interpreterArguments[] = {program, includePath.data(), scriptPath.data(), flag, portArgument.data(), nullptr};
    int interpreterArgc = 5;
    char** interpreterArgv = interpreterArguments;
    char** interpreterEnvironment = cleanEnvironment;
    PERL_SYS_INIT3(&interpreterArgc, &interpreterArgv, &interpreterEnvironment);
    auto* my_perl = perl_alloc();
    if (!my_perl) return 70;
    perl_construct(my_perl);
    const auto parsed = perl_parse(my_perl, bindSystemPerlExtensions, interpreterArgc, interpreterArgv, interpreterEnvironment);
    const auto status = parsed == 0 ? perl_run(my_perl) : parsed;
    perl_destruct(my_perl);
    perl_free(my_perl);
    PERL_SYS_TERM();
    return status;
}
