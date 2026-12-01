#include "../module.hpp"
#include "estimate.h"

#include <algorithm>
#include <charconv>
#include <mutex>
#include <optional>
#include <string_view>
#include <utility>

namespace ourin::kagari::saori {
namespace {

using texas_upstream::card_t;
using texas_upstream::player_t;

constexpr card_t unknownCard{'N', 0};
std::mutex estimateMutex;

Reply invalidArguments() {
    return {200, "-1", {}};
}

std::optional<unsigned> number(std::string_view text, unsigned minimum, unsigned maximum) {
    if (text.empty()) return std::nullopt;
    unsigned value = 0;
    const auto end = text.data() + text.size();
    const auto parsed = std::from_chars(text.data(), end, value);
    if (parsed.ec != std::errc() || parsed.ptr != end || value < minimum || value > maximum) {
        return std::nullopt;
    }
    return value;
}

std::optional<card_t> card(std::string_view text) {
    if (text == "N0") return unknownCard;
    if (text.size() < 2 || std::string_view("SHCD").find(text.front()) == std::string_view::npos) {
        return std::nullopt;
    }
    const auto rank = number(text.substr(1), 1, 13);
    if (!rank) return std::nullopt;
    return card_t{text.front(), static_cast<int>(*rank)};
}

Reply hand(const std::vector<std::string>& arguments) {
    if (arguments.size() < 3 || arguments.size() > 8) return invalidArguments();
    std::vector<card_t> cards;
    cards.reserve(7);
    for (size_t i = 1; i < arguments.size(); ++i) {
        const auto value = card(arguments[i]);
        if (!value) return invalidArguments();
        cards.push_back(*value);
    }
    cards.resize(std::max<size_t>(cards.size(), 5), unknownCard);
    const auto evaluated = texas_upstream::evaluate(cards);
    Reply reply{200, std::to_string(static_cast<int>(evaluated.main)), {}};
    reply.values.reserve(evaluated.sub.size());
    for (const auto rank : evaluated.sub) reply.values.push_back(std::to_string(rank));
    return reply;
}

Reply estimate(const std::vector<std::string>& arguments) {
    if (arguments.size() < 2) return {400, {}, {}};
    const auto boardSize = number(arguments[1], 0, 5);
    if (!boardSize || arguments.size() <= 2 + *boardSize) return invalidArguments();

    std::vector<card_t> board;
    board.reserve(*boardSize);
    for (size_t i = 2; i < 2 + *boardSize; ++i) {
        const auto value = card(arguments[i]);
        if (!value) return invalidArguments();
        board.push_back(*value);
    }
    const auto playerCount = number(arguments[2 + *boardSize], 1, 10);
    if (!playerCount) return invalidArguments();

    std::vector<player_t> players;
    players.reserve(*playerCount);
    const size_t firstPlayer = 3 + *boardSize;
    const auto end = std::min(arguments.size(), firstPlayer + 2 * *playerCount);
    for (size_t i = firstPlayer; i < end; i += 2) {
        const auto first = card(arguments[i]);
        const auto second = i + 1 < end ? card(arguments[i + 1]) : std::optional<card_t>(unknownCard);
        if (!first || !second) return invalidArguments();
        players.push_back({{*first, *second}});
    }
    // The upstream Monte Carlo engine holds a single PRNG. Keep requests from
    // different ghost instances from advancing it concurrently.
    const std::lock_guard<std::mutex> guard(estimateMutex);
    const auto rate = texas_upstream::estimate(std::move(board), static_cast<int>(*playerCount), std::move(players));
    return {200, std::to_string(rate), {}};
}

class TexasHoldem final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        if (arguments.empty()) return {400, {}, {}};
        if (arguments[0] == "hand") return hand(arguments);
        if (arguments[0] == "estimate") return estimate(arguments);
        return invalidArguments();
    }
};

} // namespace

std::unique_ptr<Module> openTexasHoldem(const std::filesystem::path&) {
    return std::make_unique<TexasHoldem>();
}

} // namespace ourin::kagari::saori
