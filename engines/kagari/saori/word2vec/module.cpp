#include "../module.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <charconv>
#include <cmath>
#include <cstdlib>
#include <fcntl.h>
#include <iomanip>
#include <locale>
#include <numeric>
#include <optional>
#include <sstream>
#include <sys/stat.h>
#include <thread>
#include <type_traits>
#include <unordered_map>
#include <unistd.h>
#include <xlocale.h>
#include <zlib.h>

namespace ourin::kagari::saori {
namespace {

constexpr std::size_t dimensions = 300;
constexpr std::size_t maxWords = 100'000;
constexpr std::size_t maxCompressed = 128 * 1024 * 1024;
constexpr std::size_t maxExpanded = 512 * 1024 * 1024;
constexpr std::size_t maxLine = 256;

// The author's data.gz contains a UTF-8 word and 300 newline-separated components per record.
using Model = std::unordered_map<std::string, std::array<float, dimensions>>;
using Sum = std::array<double, dimensions>;

enum class Line { value, end, invalid };

class ModelLines {
public:
    explicit ModelLines(gzFile file) : file_(file) {}

    Line read(std::string& line) {
        line.clear();
        for (;;) {
            if (remaining_.empty()) {
                const int count = gzread(file_, buffer_.data(), static_cast<unsigned>(buffer_.size()));
                if (count <= 0) {
                    int error = Z_OK;
                    gzerror(file_, &error);
                    if (count < 0 || !gzeof(file_) || (error != Z_OK && error != Z_STREAM_END)) return Line::invalid;
                    return line.empty() ? Line::end : Line::value;
                }
                if (static_cast<std::size_t>(count) > maxExpanded - expanded_) return Line::invalid;
                expanded_ += count;
                remaining_ = std::string_view(buffer_.data(), count);
            }
            const auto newline = remaining_.find('\n');
            const auto part = remaining_.substr(0, newline);
            if (part.size() > maxLine - line.size()) return Line::invalid;
            line.append(part);
            remaining_.remove_prefix(part.size() + (newline != std::string_view::npos ? 1 : 0));
            if (newline != std::string_view::npos) {
                if (!line.empty() && line.back() == '\r') line.pop_back();
                return Line::value;
            }
        }
    }

private:
    gzFile file_;
    std::array<char, 64 * 1024> buffer_;
    std::string_view remaining_;
    std::size_t expanded_ = 0;
};

std::optional<Model> readModel(const std::filesystem::path& path, const std::atomic<bool>& cancelled) {
    const int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return std::nullopt;
    struct stat info{};
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) || info.st_size <= 0 ||
        static_cast<std::size_t>(info.st_size) > maxCompressed) {
        close(fd);
        return std::nullopt;
    }
    using Gzip = std::unique_ptr<std::remove_pointer_t<gzFile>, decltype(&gzclose)>;
    const Gzip file(gzdopen(fd, "rb"), gzclose);
    if (!file) {
        close(fd);
        return std::nullopt;
    }
    using Locale = std::unique_ptr<std::remove_pointer_t<locale_t>, decltype(&freelocale)>;
    const Locale numericLocale(newlocale(LC_NUMERIC_MASK, "C", nullptr), freelocale);
    if (gzdirect(file.get()) || !numericLocale) return std::nullopt;

    Model model;
    ModelLines lines(file.get());
    std::string word, scalar;
    while (!cancelled.load(std::memory_order_relaxed)) {
        const auto next = lines.read(word);
        if (next == Line::end) return model.empty() ? std::nullopt : std::optional<Model>(std::move(model));
        if (next != Line::value || word.empty() || word.find('\0') != word.npos || model.size() == maxWords) {
            return std::nullopt;
        }
        std::array<float, dimensions> vector;
        for (auto& component : vector) {
            if (lines.read(scalar) != Line::value || scalar.empty()) return std::nullopt;
            char* end = nullptr;
            component = strtof_l(scalar.c_str(), &end, numericLocale.get());
            if (end != scalar.data() + scalar.size() || !std::isfinite(component)) return std::nullopt;
        }
        if (!model.emplace(word, vector).second) return std::nullopt;
    }
    return std::nullopt;
}

class Word2Vec final : public Module {
public:
    explicit Word2Vec(const std::filesystem::path& file)
        : worker_([this, file] {
              try {
                  if (auto loaded = readModel(file, cancelled_)) {
                      model_ = std::move(*loaded);
                      state_.store(State::ready, std::memory_order_release);
                      return;
                  }
              } catch (...) {
                  // Allocation and filesystem failures are visible through the SAORI availability command.
              }
              state_.store(State::failed, std::memory_order_release);
          }) {}

    ~Word2Vec() override {
        cancelled_.store(true, std::memory_order_relaxed);
        worker_.join();
    }

    Reply request(const std::vector<std::string>& arguments) override {
        if (arguments.empty()) return {400, {}, {}};
        const auto state = state_.load(std::memory_order_acquire);
        if (arguments[0] == "available" && arguments.size() == 1) {
            return {200, state == State::ready ? "true" : state == State::loading ? "loading" : "false", {}};
        }
        const bool extended = arguments[0] == "similarity_ex";
        if (!extended && (arguments[0] != "similarity" || arguments.size() != 3)) return {400, {}, {}};
        if (state != State::ready) return {503, {}, {}};

        Sum left{}, right{};
        if (extended) {
            std::size_t position = 1;
            if (!group(left, arguments, position) || !group(right, arguments, position) || position != arguments.size()) {
                return {400, {}, {}};
            }
        } else {
            sum(left, arguments[1], 1);
            sum(right, arguments[2], 1);
        }
        const auto norm = std::sqrt(dot(left, left) * dot(right, right));
        if (norm == 0) return {200, "0", {}};
        std::ostringstream result;
        result.imbue(std::locale::classic());
        result << std::setprecision(12) << std::clamp(dot(left, right) / norm, -1.0, 1.0);
        return {200, result.str(), {}};
    }

private:
    enum class State { loading, ready, failed };
    std::atomic<bool> cancelled_{false};
    // A ready state publishes the immutable model. Joining the worker precedes deletion.
    std::atomic<State> state_{State::loading};
    Model model_;
    std::thread worker_;

    void sum(Sum& into, const std::string& word, int sign) const {
        const auto vector = model_.find(word);
        if (vector == model_.end()) return;
        for (std::size_t i = 0; i < dimensions; ++i) into[i] += sign * static_cast<double>(vector->second[i]);
    }

    bool group(Sum& into, const std::vector<std::string>& arguments, std::size_t& position) const {
        if (position >= arguments.size()) return false;
        const auto& countText = arguments[position++];
        const auto end = countText.data() + countText.size();
        std::size_t count = 0;
        const auto parsed = std::from_chars(countText.data(), end, count);
        if (parsed.ec != std::errc{} || parsed.ptr != end || count > arguments.size() - position) return false;
        for (std::size_t index = 0; index < count; ++index) {
            const auto& term = arguments[position++];
            if (term.size() < 2 || (term.front() != '+' && term.front() != '-')) return false;
            sum(into, term.substr(1), term.front() == '+' ? 1 : -1);
        }
        return true;
    }

    static double dot(const Sum& left, const Sum& right) {
        return std::inner_product(left.begin(), left.end(), right.begin(), 0.0);
    }
};

}

std::unique_ptr<Module> openWord2Vec(const std::filesystem::path& directory) {
    return std::make_unique<Word2Vec>(directory / "data.gz");
}

} // namespace ourin::kagari::saori
