// Derived from MahjongUtil v1.0.0 by Don. See LICENSE.MahjongUtil.txt and UPSTREAM.json.
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <cstdint>
#include <limits>
#include <mutex>
#include <optional>
#include <unordered_map>
#include <unordered_set>

namespace ourin::kagari::saori {
namespace {

constexpr std::string_view suits = "mpsz";
constexpr int rankCount = 9;
constexpr std::size_t maxValues = 256;
using Suit = std::array<unsigned char, rankCount>;
using Tiles = std::array<Suit, suits.size()>;

struct Hand {
    Tiles closed{};
    std::vector<std::string_view> exposed;
};

std::optional<Hand> parseHand(std::string_view text) {
    Hand hand;
    Tiles seen{};
    std::size_t offset = 0;
    auto tile = [&]() -> int {
        if (text.size() - offset < 2) return -1;
        const auto suit = suits.find(text[offset + 1]);
        const auto rank = text[offset] - '1';
        if (suit == std::string_view::npos || rank < 0 || rank >= (suit == 3 ? 7 : rankCount)) return -1;
        offset += 2;
        if (++seen[suit][rank] > 4) return -1;
        return static_cast<int>(suit) * rankCount + rank;
    };
    while (offset < text.size() && text[offset] != '<' && text[offset] != '(') {
        const auto index = tile();
        if (index < 0) return std::nullopt;
        ++hand.closed[index / rankCount][index % rankCount];
    }
    if (offset == 0) return std::nullopt;

    while (offset < text.size()) {
        const std::size_t start = offset;
        const char open = text[offset++];
        if ((open != '<' && open != '(') || hand.exposed.size() == 4) return std::nullopt;
        const char close = open == '<' ? '>' : ')';
        const auto end = text.find(close, offset);
        if (end == std::string_view::npos) return std::nullopt;
        const auto size = end - offset;
        if (size != 8 && (size != 6 || open != '<')) return std::nullopt;
        std::array<int, 4> indices{};
        for (std::size_t i = 0; i < size / 2; ++i) {
            indices[i] = tile();
            if (indices[i] < 0) return std::nullopt;
        }
        const int first = indices[0];
        const bool identical = std::all_of(indices.begin() + 1, indices.begin() + size / 2,
                                           [first](int index) { return index == first; });
        const bool sequence = size == 6 && first / rankCount < 3 && first % rankCount <= 6 &&
                              indices[1] == first + 1 && indices[2] == first + 2;
        if (!identical && !sequence) return std::nullopt;
        ++offset;
        hand.exposed.push_back(text.substr(start, offset - start));
    }
    return hand;
}

enum class Group { single, pair, adjacent, gap, triple, sequence };
constexpr int groupsPerRank = 6;
constexpr int groupsPerSuit = groupsPerRank * rankCount;

char groupCode(int rank, Group type) {
    return static_cast<char>(rank * groupsPerRank + static_cast<int>(type) + 1);
}

struct Counts {
    int melds = 0;
    int waits = 0;
    int singles = 0;

    bool operator==(const Counts& rhs) const {
        return melds == rhs.melds && waits == rhs.waits && singles == rhs.singles;
    }
    Counts operator+(const Counts& rhs) const {
        return {melds + rhs.melds, waits + rhs.waits, singles + rhs.singles};
    }
};

struct Pattern {
    Counts counts;
    std::string order;
    std::string key;
};

// Keep alternatives in the published branch order. Identical unordered
// groups may reach many recursion leaves, but only the first survives in its
// final output. A bound per count tuple preserves every possible score.
struct Best {
    int score = -1;
    std::vector<Pattern> patterns;

    void merge(const Best& source, int bonus, char group, Counts added) {
        const int candidate = source.score + bonus;
        if (candidate < score) return;
        if (candidate > score) {
            score = candidate;
            patterns.clear();
        }
        for (const auto& suffix : source.patterns) {
            Pattern pattern{added + suffix.counts, group + suffix.order, suffix.key};
            pattern.key.insert(std::lower_bound(pattern.key.begin(), pattern.key.end(), group), group);
            std::size_t similar = 0;
            bool duplicate = false;
            for (const auto& previous : patterns) {
                if (previous.key == pattern.key) {
                    duplicate = true;
                    break;
                }
                if (previous.counts == pattern.counts) ++similar;
            }
            if (!duplicate && similar < maxValues) patterns.push_back(std::move(pattern));
        }
    }
};

std::uint32_t stateKey(const Suit& tiles, int rank) {
    auto key = static_cast<std::uint32_t>(rank);
    for (const auto count : tiles) key = (key << 3) | count;
    return key;
}

int maximumWaits(const Suit& tiles, int start) {
    // For sorted tiles with a distance limit of two, matching the first
    // pair that fits cannot reduce the maximum number of disjoint pairs.
    int pending = -3;
    int pairs = 0;
    for (int rank = start; rank < rankCount; ++rank) {
        int copies = tiles[rank];
        if (copies == 0) continue;
        if (rank - pending <= 2) {
            ++pairs;
            --copies;
        }
        pairs += copies / 2;
        pending = copies % 2 ? rank : -3;
    }
    return pairs;
}

struct AnalysisCapacityExceeded {};

class SuitedPatterns {
public:
    using Melds = std::array<Best, 2>;

    void beginRequest() {
        if (waits_.size() + melds_.size() > 8192 || storedPatterns_ > 16384) clear();
    }

    void clear() {
        waits_.clear();
        melds_.clear();
        storedPatterns_ = 0;
    }

    const Melds& melds(const Suit& tiles, int rank = 0) {
        const auto key = stateKey(tiles, rank);
        if (const auto found = melds_.find(key); found != melds_.end()) return found->second;
        Melds result;
        if (rank == rankCount) {
            const auto& wait = waits(tiles, 0);
            result = {wait, wait};
        } else {
            // Reference priorities are 2*melds+waits and 10*melds+waits.
            result = melds(tiles, rank + 1);
            if (rank <= 6 && tiles[rank] && tiles[rank + 1] && tiles[rank + 2]) {
                auto remaining = tiles;
                --remaining[rank];
                --remaining[rank + 1];
                --remaining[rank + 2];
                const auto& next = melds(remaining, rank);
                const auto group = groupCode(rank, Group::sequence);
                result[0].merge(next[0], 2, group, {1, 0, 0});
                result[1].merge(next[1], 10, group, {1, 0, 0});
            }
            if (tiles[rank] >= 3) {
                auto remaining = tiles;
                remaining[rank] -= 3;
                const auto& next = melds(remaining, rank);
                const auto group = groupCode(rank, Group::triple);
                result[0].merge(next[0], 2, group, {1, 0, 0});
                result[1].merge(next[1], 10, group, {1, 0, 0});
            }
        }
        charge(result[0].patterns.size() + result[1].patterns.size());
        return melds_.emplace(key, std::move(result)).first->second;
    }

private:
    std::unordered_map<std::uint32_t, Best> waits_;
    std::unordered_map<std::uint32_t, Melds> melds_;
    std::size_t storedPatterns_ = 0;

    void charge(std::size_t patterns) {
        // The published API accepts unusual oversized hands. Limit the
        // combinatorial work without imposing a fixed number of tiles.
        if (storedPatterns_ + patterns > 200000 || waits_.size() + melds_.size() > 80000) {
            throw AnalysisCapacityExceeded{};
        }
        storedPatterns_ += patterns;
    }

    const Best& waits(const Suit& tiles, int rank) {
        const auto key = stateKey(tiles, rank);
        if (const auto found = waits_.find(key); found != waits_.end()) return found->second;
        Best result;
        if (rank == rankCount) {
            result.score = 0;
            // v1.0.0 emits one decomposition per remaining isolated tile.
            for (int i = 0; i < rankCount; ++i) {
                if (tiles[i]) {
                    std::string one(1, groupCode(i, Group::single));
                    result.patterns.push_back({{0, 0, 1}, one, one});
                }
            }
            if (result.patterns.empty()) result.patterns.push_back({});
        } else {
            result.score = maximumWaits(tiles, rank);
            if (maximumWaits(tiles, rank + 1) == result.score) result = waits(tiles, rank + 1);
            auto addGroup = [&](int distance, Group type) {
                auto remaining = tiles;
                --remaining[rank];
                --remaining[rank + distance];
                if (maximumWaits(remaining, rank) + 1 == result.score) {
                    result.merge(waits(remaining, rank), 1, groupCode(rank, type), {0, 1, 0});
                }
            };
            if (rank <= 6 && tiles[rank] && tiles[rank + 2]) addGroup(2, Group::gap);
            if (rank <= 7 && tiles[rank] && tiles[rank + 1]) addGroup(1, Group::adjacent);
            if (tiles[rank] >= 2) addGroup(0, Group::pair);
        }
        charge(result.patterns.size());
        return waits_.emplace(key, std::move(result)).first->second;
    }
};

void addSuit(std::string& destination, std::string_view groups, int suit) {
    for (const auto group : groups) destination += static_cast<char>(group + suit * groupsPerSuit);
}

std::string render(std::string_view groups, bool hasHead, const std::vector<std::string_view>& exposed) {
    std::string text;
    for (std::size_t i = 0; i < groups.size(); ++i) {
        const auto code = static_cast<unsigned char>(groups[i]) - 1;
        const char suit = suits[code / groupsPerSuit];
        const char rank = static_cast<char>('1' + (code / groupsPerRank) % rankCount);
        if (i > 0 || !hasHead) text += ',';
        auto append = [&](char digit) {
            text += digit;
            text += suit;
        };
        append(rank);
        switch (static_cast<Group>(code % groupsPerRank)) {
        case Group::single: break;
        case Group::pair: append(rank); break;
        case Group::adjacent: append(static_cast<char>(rank + 1)); break;
        case Group::gap: append(static_cast<char>(rank + 2)); break;
        case Group::triple: append(rank); append(rank); break;
        case Group::sequence: append(static_cast<char>(rank + 1)); append(static_cast<char>(rank + 2)); break;
        }
    }
    for (const auto meld : exposed) {
        text += ',';
        text += meld;
    }
    return text;
}

int distance(Counts counts, bool hasHead) {
    // The overflow corrections and isolated-tile accounting follow CalcShanten.
    if (counts.melds > 4) {
        counts.waits += counts.melds - 4;
        counts.melds = 4;
    }
    if (counts.melds + counts.waits > 4) {
        counts.singles += counts.melds + counts.waits - 4;
        counts.waits = 4 - counts.melds;
    }
    const int blocks = hasHead ? 4 : 5;
    counts.singles = std::min(counts.singles, blocks - counts.melds - counts.waits);
    if (hasHead) ++counts.waits;
    return 13 - 3 * counts.melds - 2 * counts.waits - counts.singles;
}

struct Alternatives {
    std::vector<const Pattern*> ordered;
    std::vector<Counts> counts;

    explicit Alternatives(const SuitedPatterns::Melds& suits) {
        std::unordered_set<std::string_view> seen;
        for (const auto& best : suits) {
            for (const auto& pattern : best.patterns) {
                if (!seen.insert(pattern.key).second) continue;
                ordered.push_back(&pattern);
                if (std::find(counts.begin(), counts.end(), pattern.counts) == counts.end()) {
                    counts.push_back(pattern.counts);
                }
            }
        }
    }
};

struct HeadCase {
    // Zero represents an empty head. Otherwise the code includes its suit.
    char head;
    Alternatives man;
    Alternatives pin;
    Alternatives sou;
    std::string honors;
    Counts fixed;

    HeadCase(char group, const Tiles& tiles, Counts outside, SuitedPatterns& solver)
        : head(group), man(solver.melds(tiles[0])), pin(solver.melds(tiles[1])), sou(solver.melds(tiles[2])), fixed(outside) {
        auto honorsTiles = tiles[3];
        for (int i = 0; i < 7; ++i) {
            if (honorsTiles[i] >= 3) {
                ++fixed.melds;
                honors += groupCode(i, Group::triple);
                honorsTiles[i] -= 3;
            }
        }
        for (int i = 0; i < 7; ++i) {
            if (honorsTiles[i] == 2) {
                ++fixed.waits;
                honors += groupCode(i, Group::pair);
            }
        }
    }

    int minimum() const {
        int score = std::numeric_limits<int>::max();
        for (const auto m : man.counts) {
            for (const auto p : pin.counts) {
                for (const auto s : sou.counts) score = std::min(score, distance(fixed + m + p + s, head != 0));
            }
        }
        return score;
    }

    void addValues(int best, std::string_view isolated, const Hand& hand,
                   std::unordered_set<std::string>& seen, std::vector<std::string>& values) const {
        const bool hasHead = head != 0;
        for (const auto* m : man.ordered) {
            for (const auto* p : pin.ordered) {
                const auto running = fixed + m->counts + p->counts;
                if (std::none_of(sou.counts.begin(), sou.counts.end(), [&](Counts s) {
                    return distance(running + s, hasHead) == best;
                })) continue;
                for (const auto* s : sou.ordered) {
                    if (distance(running + s->counts, hasHead) != best) continue;
                    std::string groups;
                    if (hasHead) groups += head;
                    addSuit(groups, m->order, 0);
                    addSuit(groups, p->order, 1);
                    addSuit(groups, s->order, 2);
                    addSuit(groups, honors, 3);
                    groups += isolated;
                    auto key = groups;
                    std::sort(key.begin(), key.end());
                    if (seen.insert(std::move(key)).second) values.push_back(render(groups, hasHead, hand.exposed));
                    if (values.size() == maxValues) return;
                }
            }
        }
    }
};

class MahjongUtilModule final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        if (arguments.size() < 2 || arguments[0] != "shanten_normal") return {400, {}, {}};
        const auto hand = parseHand(arguments[1]);
        if (!hand) return {400, {}, {}};
        std::lock_guard lock(mutex_);
        solver_.beginRequest();
        try {
            return normal(*hand);
        } catch (AnalysisCapacityExceeded) {
            solver_.clear();
            return {503, {}, {}};
        }
    }

private:
    std::mutex mutex_;
    SuitedPatterns solver_;

    Reply normal(const Hand& hand) {
        auto remaining = hand.closed;
        std::string isolated;
        for (int suit = 0; suit < static_cast<int>(suits.size()); ++suit) {
            for (int rank = 0; rank < rankCount; ++rank) {
                if (hand.closed[suit][rank] != 1) continue;
                const auto start = std::max(0, rank - 2);
                const auto end = std::min(rankCount, rank + 3);
                bool neighbor = false;
                for (int i = start; i < end; ++i) {
                    if (i != rank && hand.closed[suit][i] != 0) neighbor = true;
                }
                if (suit == 3 || !neighbor) {
                    remaining[suit][rank] = 0;
                    addSuit(isolated, std::string(1, groupCode(rank, Group::single)), suit);
                }
            }
        }

        const Counts outside{static_cast<int>(hand.exposed.size()), 0, static_cast<int>(isolated.size())};
        std::vector<HeadCase> heads;
        for (int suit = 0; suit < static_cast<int>(suits.size()); ++suit) {
            for (int rank = 0; rank < rankCount; ++rank) {
                if (remaining[suit][rank] < 2) continue;
                auto reduced = remaining;
                reduced[suit][rank] -= 2;
                const auto group = static_cast<char>(groupCode(rank, Group::pair) + suit * groupsPerSuit);
                heads.emplace_back(group, reduced, outside, solver_);
            }
        }
        heads.emplace_back(0, remaining, outside, solver_);
        int best = std::numeric_limits<int>::max();
        for (const auto& head : heads) best = std::min(best, head.minimum());
        std::vector<std::string> values;
        std::unordered_set<std::string> seen;
        for (const auto& head : heads) {
            head.addValues(best, isolated, hand, seen, values);
            if (values.size() == maxValues) break;
        }
        return {200, std::to_string(best), std::move(values)};
    }
};

} // namespace

std::unique_ptr<Module> openMahjongUtil(const std::filesystem::path&) {
    return std::make_unique<MahjongUtilModule>();
}

} // namespace ourin::kagari::saori
