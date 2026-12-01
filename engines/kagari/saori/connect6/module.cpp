// SPDX-License-Identifier: MIT
#include "../module.hpp"

#include "connect6.h"

#include <algorithm>
#include <charconv>
#include <cstdlib>
#include <mutex>
#include <optional>
#include <random>
#include <string_view>

namespace ourin::kagari::saori {
namespace {

std::optional<int> integer(std::string_view input) {
    int value;
    const auto end = input.data() + input.size();
    const auto parsed = std::from_chars(input.data(), end, value);
    if (parsed.ec != std::errc{} || parsed.ptr != end) return std::nullopt;
    return value;
}

std::string coordinate(move_t move) {
    return std::to_string(move % kSize) + "," + std::to_string(move / kSize);
}

struct SearchScope {
    explicit SearchScope(unsigned seed) { mio_search::begin(seed); }
    ~SearchScope() { mio_search::end(); }
};

class Connect6Module final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        std::lock_guard lock(mutex_);
        if (arguments.empty()) return {204, {}, {}};
        const auto& command = arguments.front();
        if (command == "init") {
            board_.init();
            return {};
        }
        if (command == "board") return {200, board_.board(), {}};
        if (command == "teban") return {200, board_.isBlack() ? "Black" : "White", {}};
        if (command == "isGameOver") return gameStatus();
        if (command == "put") return put(arguments);
        if (command == "genHits") {
            const auto moves = board_.generateMoves();
            Reply reply{200, std::to_string(moves.size()), {}};
            reply.values.reserve(moves.size());
            for (const auto move : moves) reply.values.push_back(coordinate(move));
            return reply;
        }
        if (command == "search") return search(arguments);
        return {};
    }

private:
    std::mutex mutex_;
    Connect6<score_t> board_;
    std::mt19937 random_{arc4random()};

    Reply gameStatus() const {
        switch (board_.isGameOver()) {
        case State::Continue: return {200, "False", {"Continue"}};
        case State::Draw: return {200, "True", {"Draw"}};
        case State::Win: return {200, "True", {board_.isBlack() ? "Black" : "White"}};
        case State::Lose: return {200, "True", {board_.isBlack() ? "White" : "Black"}};
        }
        return {500, {}, {}};
    }

    bool available(move_t move) const {
        return move >= 0 && move < kBoardSize && !board_.getPlayer().test(move) && !board_.getOpponent().test(move);
    }

    Reply put(const std::vector<std::string>& arguments) {
        if (arguments.size() < 3 || board_.isGameOver() != State::Continue) return {400, {}, {}};
        const auto x = integer(arguments[1]);
        const auto y = integer(arguments[2]);
        if (!x || !y || *x < 0 || *x >= kSize || *y < 0 || *y >= kSize) return {400, {}, {}};
        const auto move = *y * kSize + *x;
        if (!available(move)) return {400, {}, {}};
        board_.move(move);
        return {200, "true", {}};
    }

    Reply search(const std::vector<std::string>& arguments) {
        if (board_.isGameOver() != State::Continue) return {204, {}, {}};
        const auto factor = arguments.size() > 1 ? integer(arguments[1]).value_or(1) : 1;
        board_.setRandomMoveFactor(std::clamp(factor, 1, 8));
        SearchScope scope(static_cast<unsigned>(random_()));
        auto hit = board_.search(1);
        if (!available(hit.move)) {
            const auto moves = board_.generateMoves();
            if (moves.empty()) return {204, {}, {}};
            hit = {moves.front(), 0};
        }
        return {200, std::to_string(hit.move), {coordinate(hit.move), std::to_string(hit.score)}};
    }
};

} // namespace

std::unique_ptr<Module> openConnect6(const std::filesystem::path&) {
    return std::make_unique<Connect6Module>();
}

} // namespace ourin::kagari::saori
