#pragma once

#include <string>
#include <thread>
#include <nlohmann/json.hpp>
#include "DictionaryManager.hpp"
#include "MessageManager.hpp"
#include "VM.hpp"

class YayaCore : public VMCallback {
public:
    YayaCore();
    std::string processCommand(const std::string &line);
    
    // VMCallback interface
    nlohmann::json fileOperation(const std::string& op, const nlohmann::json& params) override;
    nlohmann::json executeCommand(const std::string& command, bool wait) override;
    nlohmann::json executeCommandWithArguments(const std::string& command, bool wait, const std::string& arguments) override;
    nlohmann::json pluginOperation(const std::string& op, const nlohmann::json& params) override;
    nlohmann::json fmoOperation(const std::string& op, const nlohmann::json& params) override;

    // Dynamic dictionary operations (Phase 6)
    bool dicLoad(const std::string& relativePath, const std::string& encoding) override;
    bool dicUnload(const std::string& relativePath) override;
    
private:
    DictionaryManager dictManager;
    MessageManager messageManager;
    // load / request / unload を処理するスレッド。ホストとの往復はここからだけ行う。
    std::thread::id mainThread_ = std::this_thread::get_id();
    std::string requestHostOperation(const std::string& type, const nlohmann::json& params);
    nlohmann::json handlePluginOperation(const std::string& op, const nlohmann::json& params);
};
