#pragma once

#include <functional>
#include <string>
#include <vector>

#include "SaoriClient.h"

// Optional JSONL callback to Ourin. All parameters at this boundary are still
// in SATORI's internal CP932 encoding, including preset and empty arguments.
namespace host_saori {

using Arguments = std::vector<std::string>;
using Exchange = std::function<int(const std::string& op, const std::string& name,
                                   const Arguments&, bool local, std::string&, Arguments&)>;

inline Exchange exchange;

class Client final : public SaoriClient {
    std::string module;

    explicit Client(const std::string& name) : module(name) {}

public:
    static Client* open(const std::string& name) {
        std::string result;
        Arguments values;
        if (!exchange || exchange("open", name, {}, true, result, values) != 200) return nullptr;
        return new Client(name);
    }

    void unload() override {
        std::string result;
        Arguments values;
        if (exchange) exchange("close", module, {}, true, result, values);
    }

    int request(const Arguments& arguments, bool local, std::string& result,
                Arguments& values) override {
        result.clear();
        values.clear();
        if (!exchange) return 500;
        return exchange("execute", module, arguments, local, result, values);
    }
};

} // namespace host_saori
