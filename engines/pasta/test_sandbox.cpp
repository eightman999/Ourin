#include "sandbox.hpp"

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <cstdlib>
#include <dlfcn.h>
#include <fcntl.h>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <string_view>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

namespace {

namespace fs = std::filesystem;

void check(bool ok, const char* description) {
    if (!ok) throw std::runtime_error(description);
}

bool denied(int error) { return error == EPERM || error == EACCES; }

void denyOpen(const fs::path& path, int mode) {
    const auto fd = open(path.c_str(), mode);
    const auto error = errno;
    if (fd >= 0) close(fd);
    check(fd == -1 && denied(error), "outside/module boundary did not deny open");
}

char readMarker(const fs::path& path) {
    const auto fd = open(path.c_str(), O_RDONLY);
    check(fd >= 0, "marker was unreadable");
    char value = '\0';
    check(read(fd, &value, 1) == 1 && close(fd) == 0, "marker could not be read");
    return value;
}

void testExecutableMapping(const fs::path& path, bool shouldAllow) {
    void* handle = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
    const char* error = handle ? nullptr : dlerror();
    if (handle) dlclose(handle);
    if (shouldAllow) {
        if (!handle) throw std::runtime_error(error ? error : "unreadable executable canary");
    } else {
        check(!handle, "sandbox allowed executable mapping");
        const std::string_view message = error ? error : "";
        if (message.find("file-map-executable") == message.npos && message.find("sandbox") == message.npos) {
            throw std::runtime_error("unexpected executable mapping error: " + std::string(message));
        }
    }
}

void testNetwork() {
    for (bool listener : {false, true}) {
        const auto fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            check(denied(errno), "unexpected TCP socket error");
            continue;
        }
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_port = htons(listener ? 0 : 9);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        const auto* destination = reinterpret_cast<sockaddr*>(&address);
        const auto result = listener ? bind(fd, destination, sizeof(address)) : connect(fd, destination, sizeof(address));
        const auto error = errno;
        close(fd);
        check(result == -1 && denied(error), "TCP connect/bind was not denied");
    }

    const auto fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        check(denied(errno), "unexpected UNIX socket error");
        return;
    }
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    constexpr char name[] = "local-probe.sock";
    std::copy(std::begin(name), std::end(name), address.sun_path);
    const auto result = bind(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address));
    const auto error = errno;
    close(fd);
    check(result == -1 && denied(error), "UNIX socket bind was not denied");
}

void testProcess() {
    const auto child = fork();
    if (child == 0) _exit(1);
    const auto error = errno;
    if (child > 0) waitpid(child, nullptr, 0);
    check(child == -1 && denied(error), "fork was not denied");
    char path[] = "/usr/bin/true";
    char* const args[] = {path, nullptr};
    char* const env[] = {nullptr};
    execve(path, args, env);
    // A successful replacement would skip the harness's proof line.
    check(denied(errno), "exec was not denied");
}

} // namespace

int main(int argc, char** argv) {
    try {
        if (argc == 3 && std::string_view(argv[1]) == "--preflight") {
            testExecutableMapping(argv[2], true);
            return 0;
        }
        check(argc == 4, "expected module path, outside canary and inherited descriptor");
        const auto scope = ourin::pasta::GhostScope::forModule(argv[1]);
        check(scope.has_value(), "nested package was not accepted");
        const fs::path outside = argv[2];
        const auto inheritedFD = static_cast<int>(std::strtol(argv[3], nullptr, 10));
        const auto shell = scope->package / "shell/shell.txt";
        const auto master = scope->module.parent_path().parent_path();
        const auto executable = scope->module / "executable-canary.dylib";
        check(readMarker(outside) == 'o' && fcntl(inheritedFD, F_GETFD) >= 0, "invalid outside canary");

        check(ourin::pasta::closeInheritedDescriptors(), "cannot close inherited descriptors");
        check(fcntl(inheritedFD, F_GETFD) == -1 && errno == EBADF, "outside descriptor was inherited");
        check(scope->enter(), "production sandbox failed");
        check(readMarker(shell) == 's' && readMarker("allowed.txt") == 'm', "allowed relative read was denied");
        const int output = open("written.txt", O_CREAT | O_EXCL | O_WRONLY, 0600);
        check(output >= 0 && write(output, "ok", 2) == 2 && close(output) == 0, "allowed write was denied");
        denyOpen(shell, O_WRONLY);
        denyOpen(master / "outside-module.txt", O_WRONLY);
        denyOpen(outside, O_RDONLY);
        denyOpen(outside, O_WRONLY);
        denyOpen("outside-link", O_RDONLY);
        denyOpen("outside-link", O_WRONLY);
        testExecutableMapping(executable, false);
        testNetwork();
        testProcess();
        bool threadRan = false;
        std::thread([&] { threadRan = true; }).join();
        check(threadRan, "ordinary actor thread was denied");
        std::cout << "PASS: Pasta Seatbelt kernel denials and approved module/package operations\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
