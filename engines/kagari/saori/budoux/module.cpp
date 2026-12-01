// The classifier and line grouping follow Tatakinov/saori_budoux (MIT).
// This adapter keeps the configured model and its weight sum in each SAORI instance.
#include "../module.hpp"

#include <array>
#include <cstdint>
#include <fstream>
#include <limits>
#include <sstream>
#include <utility>

#include "nlohmann/json.hpp"
#include "utf8string.h"

namespace ourin::kagari::saori {
namespace {

using Json = nlohmann::json;
namespace fs = std::filesystem;

struct FeatureWindow {
    const char* name;
    int start;
    int length;
};

constexpr std::array<FeatureWindow, 13> features{{
    {"UW1", -3, 1}, {"UW2", -2, 1}, {"UW3", -1, 1}, {"UW4", 0, 1},
    {"UW5", 1, 1}, {"UW6", 2, 1}, {"BW1", -2, 2}, {"BW2", -1, 2},
    {"BW3", 0, 2}, {"TW1", -3, 3}, {"TW2", -2, 3}, {"TW3", -1, 3}, {"TW4", 0, 3}
}};

class BudouX final : public Module {
public:
    BudouX(Json weights, std::int64_t total) : weights_(std::move(weights)), total_(total) {}

    Reply request(const std::vector<std::string>& arguments) override {
        if (arguments.empty()) return {400, {}, {}};
        int maxWidth = 0;
        if (arguments.size() > 1) std::istringstream(arguments[1]) >> maxWidth;
        const auto text = utf8string::parse(arguments[0]);
        auto result = group(split(text), maxWidth);
        return {200, std::to_string(result.size()), std::move(result)};
    }

private:
    Json weights_;
    std::int64_t total_;

    std::int64_t weight(const FeatureWindow& window, const utf8string& sequence) const {
        const auto group = weights_.find(window.name);
        if (group == weights_.end()) return 0;
        const auto value = group->find(sequence.value());
        return value == group->end() ? 0 : value->get<std::int32_t>();
    }

    std::vector<utf8string> split(utf8string text) const {
        if (text.size() == 0) return {};
        const int length = static_cast<int>(text.size());
        std::vector<utf8string> segments{text.substr(0, 1)};
        for (int index = 1; index < length; ++index) {
            std::int64_t score = -total_;
            for (const auto& window : features) {
                const int first = index + window.start;
                if (first >= 0 && first + window.length <= length) {
                    score += 2 * weight(window, text.substr(first, window.length));
                }
            }
            if (score > 0) segments.push_back(utf8string::parse(""));
            segments.back() += text[index];
        }
        return segments;
    }

    static std::vector<std::string> group(std::vector<utf8string> segments, int maxWidth) {
        std::vector<std::string> lines;
        int width = 0;
        for (auto& segment : segments) {
            const int segmentWidth = segment.width();
            if (maxWidth <= 0 || lines.empty() || width + segmentWidth > maxWidth) {
                lines.push_back(segment.value());
                width = segmentWidth;
            } else {
                lines.back() += segment.value();
                width += segmentWidth;
            }
        }
        return lines;
    }
};

}

std::unique_ptr<Module> openBudouX(const fs::path& directory) {
    const auto path = directory / "model.json";
    std::error_code error;
    if (!fs::is_regular_file(fs::symlink_status(path, error))) return nullptr;
    const auto size = fs::file_size(path, error);
    if (error || size == 0 || size > 4 * 1024 * 1024) return nullptr;

    std::ifstream stream(path, std::ios::binary);
    std::string bytes(size, '\0');
    if (!stream.read(bytes.data(), static_cast<std::streamsize>(size)) || stream.peek() != EOF) return nullptr;
    Json weights = Json::parse(bytes, nullptr, false);
    if (!weights.is_object()) return nullptr;
    std::int64_t total = 0;
    for (const auto& group : weights) {
        if (!group.is_object()) return nullptr;
        for (const auto& value : group) {
            if (!value.is_number_integer()) return nullptr;
            if (value.is_number_unsigned() && value.get<std::uint64_t>() > std::numeric_limits<std::int32_t>::max()) {
                return nullptr;
            }
            const auto weight = value.get<std::int64_t>();
            if (weight < std::numeric_limits<std::int32_t>::min() || weight > std::numeric_limits<std::int32_t>::max()) {
                return nullptr;
            }
            total += weight;
        }
    }
    return std::make_unique<BudouX>(std::move(weights), total);
}

} // namespace ourin::kagari::saori
