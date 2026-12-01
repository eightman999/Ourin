#pragma once

#include <filesystem>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

namespace ourin::kagari::saori {

struct Reply {
    int status = 200;
    std::string result;
    std::vector<std::string> values;
};

class Module {
public:
    virtual ~Module() = default;
    virtual Reply request(const std::vector<std::string>& arguments) = 0;
};

std::unique_ptr<Module> openBudouX(const std::filesystem::path& directory);
std::unique_ptr<Module> openCharlotte(const std::filesystem::path& directory);
std::unique_ptr<Module> openCocoa(const std::filesystem::path& directory);
std::unique_ptr<Module> openKay(const std::filesystem::path& directory);
std::unique_ptr<Module> openConnect6(const std::filesystem::path& directory);
std::unique_ptr<Module> openMahjongUtil(const std::filesystem::path& directory);
std::unique_ptr<Module> openSharo(const std::filesystem::path& directory);
std::unique_ptr<Module> openTexasHoldem(const std::filesystem::path& directory);
std::unique_ptr<Module> openWord2Vec(const std::filesystem::path& directory);

std::unique_ptr<Module> openBuiltin(const std::filesystem::path& root, const std::filesystem::path& dll);
std::string requestBuiltin(Module& module, std::string_view wire);

} // namespace ourin::kagari::saori
