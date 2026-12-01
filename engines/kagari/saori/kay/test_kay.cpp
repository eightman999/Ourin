// SPDX-License-Identifier: Apache-2.0
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <iostream>
#include <random>
#include <stdexcept>
#include <utility>

namespace ourin::kagari::saori {
std::unique_ptr<Module> openKay(const std::filesystem::path& directory);
}

using ourin::kagari::saori::Module;
using ourin::kagari::saori::Reply;
using ourin::kagari::saori::openKay;

namespace {

using Play = std::vector<std::pair<int, int>>;

void require(bool condition, const char* reason) {
    if (!condition) throw std::runtime_error(reason);
}

// The oracle stores every checker's coordinate. Opposing points add to 25.
// It enumerates the multiset of remaining dice and never mutates the tested module.
struct Oracle {
    std::array<std::array<int, 15>, 2> checkers;
    int turn = 0;

    Oracle() {
        for (auto& side : checkers) side = {6, 6, 6, 6, 6, 8, 8, 8, 13, 13, 13, 13, 13, 24, 24};
    }

    int winner() const {
        for (int player = 0; player < 2; ++player) {
            if (*std::max_element(checkers[player].begin(), checkers[player].end()) == 0) return player;
        }
        return -1;
    }

    std::vector<int> starts(int die) const {
        const auto& current = checkers[turn];
        const auto& opposing = checkers[1 - turn];
        const auto furthest = *std::max_element(current.begin(), current.end());
        std::vector<int> valid;
        for (const int from : current) {
            if (from == 0 || (furthest == 25 && from != 25)) continue;
            const int to = from - die;
            const bool bearingOff = to <= 0 && furthest <= 6 && (to == 0 || from == furthest);
            const bool advance = to > 0 && std::count(opposing.begin(), opposing.end(), 25 - to) < 2;
            if ((bearingOff || advance) && std::find(valid.begin(), valid.end(), from) == valid.end()) {
                valid.push_back(from);
            }
        }
        return valid;
    }

    bool apply(int from, int die) {
        const auto permitted = starts(die);
        require(std::find(permitted.begin(), permitted.end(), from) != permitted.end(),
                "Module returned an illegal checker step");
        auto& current = checkers[turn];
        auto& opposing = checkers[1 - turn];
        const auto to = std::max(0, from - die);
        *std::find(current.begin(), current.end(), from) = to;
        if (to == 0) return false;
        const auto hit = std::find(opposing.begin(), opposing.end(), 25 - to);
        if (hit == opposing.end()) return false;
        *hit = 25;
        return true;
    }

    void enumerate(const std::vector<int>& dice, Play& play, std::vector<Play>& result) const {
        bool canMove = false;
        for (std::size_t index = 0; index < dice.size(); ++index) {
            const auto die = dice[index];
            if (index != 0 && die == dice[index - 1]) continue;
            for (const auto from : starts(die)) {
                canMove = true;
                auto remaining = dice;
                remaining.erase(remaining.begin() + static_cast<std::ptrdiff_t>(index));
                auto child = *this;
                child.apply(from, die);
                play.emplace_back(from, die);
                child.enumerate(remaining, play, result);
                play.pop_back();
            }
        }
        if (!canMove) result.push_back(play);
    }

    std::vector<Play> plays(int first, int second) const {
        const std::vector<int> dice = first == second ? std::vector<int>(4, first)
            : std::vector<int>{std::min(first, second), std::max(first, second)};
        std::vector<Play> result;
        Play empty;
        enumerate(dice, empty, result);
        return result;
    }
};

std::pair<int, int> priority(const Play& play) {
    return {static_cast<int>(play.size()), play.size() == 1 ? play.front().second : 0};
}

Play readPlay(const Reply& reply) {
    require(reply.status == 200 && reply.values.size() == 4, "Invalid search response");
    std::size_t scoreSize = 0;
    const auto score = std::stod(reply.result, &scoreSize);
    require(score >= 0.0 && score <= 1.0 && scoreSize == reply.result.size(), "Invalid estimate");
    Play play;
    bool padded = false;
    for (const auto& value : reply.values) {
        const auto comma = value.find(',');
        require(comma != std::string::npos, "Invalid from,die pair");
        const auto from = std::stoi(value.substr(0, comma));
        const auto die = std::stoi(value.substr(comma + 1));
        require(std::to_string(from) + "," + std::to_string(die) == value, "Invalid decimal pair");
        if (from == 0 && die == 0) {
            padded = true;
            continue;
        }
        require(!padded && from >= 1 && from <= 25 && die >= 1 && die <= 6, "Invalid search step");
        play.emplace_back(from, die);
    }
    return play;
}

Reply commit(Module& module, const Play& play) {
    std::vector<std::string> request(9, "0");
    request[0] = "move";
    for (std::size_t index = 0; index < play.size(); ++index) {
        request[index * 2 + 1] = std::to_string(play[index].first);
        request[index * 2 + 2] = std::to_string(play[index].second);
    }
    return module.request(request);
}

void verifyProtocol() {
    auto module = openKay({});
    require(module->request({"init"}).status == 204, "init failed");
    require(module->request({"init", "wrong"}).status == 400, "Malformed init accepted");
    require(module->request({"move", "24", "1"}).status == 400, "Incomplete move accepted");
    require(module->request({"search", "10", "0", "6"}).status == 400, "Invalid die accepted");
    require(module->request({"search", "10", "7", "2"}).status == 400, "Oversized die accepted");
    require(module->request({"unknown"}).status == 204, "Unknown operation did not return no content");
    const auto initial = module->request({"search", "0", "1", "2"});
    readPlay(initial);
    const auto invalid = commit(*module, {{24, 1}, {1, 1}});
    require(invalid.status == 200 && invalid.result == "False", "Illegal turn accepted");
    require(commit(*module, {{13, 1}}).result == "False", "Accepted an opposing point with five checkers");
    require(commit(*module, {{6, 6}}).result == "False", "Allowed bearing off before all checkers were home");
    const auto malformed = commit(*module, {{24, 1}, {999, 1}});
    require(malformed.status == 400, "Out-of-range point accepted");
    require(module->request({"search", "", "1", "2"}).values == initial.values,
            "An invalid request changed the board or turn");
    require(commit(*module, {{24, 1}, {23, 2}}).result == "True", "Legal opening was rejected");
    require(commit(*module, {}).result == "True", "All-zero turn was rejected");
    require(commit(*module, {{21, 1}}).result == "True", "Pass failed to change side");
    require(module->request({"init"}).status == 204, "Restart failed");
    require(module->request({"search", "-1", "1", "2"}).values == initial.values,
            "Restart did not restore initial position");
}

struct Coverage {
    int wins[2]{};
    int hits = 0;
    int barEntries = 0;
    int passes = 0;
    int doubles = 0;
    int exactOff = 0;
    int oversizedOff = 0;
    int mandatoryHigher = 0;
    int mandatoryMaximum = 0;
    int shorterGhostTurn = 0;
    int verifiedBarPriority = 0;
};

void playGame(Module& module, unsigned int seed, Coverage& coverage) {
    require(module.request({"init"}).status == 204, "Unable to start test game");
    std::mt19937 random(seed);
    Oracle oracle;
    for (int turn = 0; turn < 500; ++turn) {
        const auto first = static_cast<int>(random() % 6 + 1);
        const auto second = static_cast<int>(random() % 6 + 1);
        const auto alternatives = oracle.plays(first, second);
        const auto best = priority(*std::max_element(alternatives.begin(), alternatives.end(),
            [](const Play& left, const Play& right) { return priority(left) < priority(right); }));
        std::vector<Play> legal;
        const Play* lowerDie = nullptr;
        for (const auto& play : alternatives) {
            if (priority(play) == best) legal.push_back(play);
            if (priority(play).first == 1 && best.first == 1 && priority(play).second < best.second) {
                lowerDie = &play;
            }
        }
        coverage.mandatoryHigher += lowerDie != nullptr;
        coverage.mandatoryMaximum += std::any_of(alternatives.begin(), alternatives.end(),
            [best](const Play& play) { return priority(play).first < best.first; });

        const auto result = readPlay(module.request({"search", turn % 2 == 0 ? "1" : "20000",
            std::to_string(first), std::to_string(second)}));
        require(std::find(legal.begin(), legal.end(), result) != legal.end(),
                "Search disagrees with the independent rule and maximum-dice oracle");

        const auto& own = oracle.checkers[oracle.turn];
        if (coverage.verifiedBarPriority == 0 && std::find(own.begin(), own.end(), 25) != own.end()) {
            for (const auto from : own) {
                if (from <= first || from == 25) continue;
                const auto& opponent = oracle.checkers[1 - oracle.turn];
                if (std::count(opponent.begin(), opponent.end(), 25 - (from - first)) >= 2) continue;
                require(commit(module, {{from, first}}).result == "False",
                        "Allowed an ordinary checker step while on the bar");
                ++coverage.verifiedBarPriority;
                break;
            }
        }

        auto selected = oracle.turn == 0 ? result : legal[random() % legal.size()];
        if (coverage.shorterGhostTurn == 0 && lowerDie) {
            // The ghost may commit the lower die after skipping the other die.
            // A move request transmits only the step it actually made.
            selected = *lowerDie;
            ++coverage.shorterGhostTurn;
        }
        coverage.passes += selected.empty();
        coverage.doubles += first == second && selected.size() == 4;
        for (const auto& [from, die] : selected) {
            coverage.hits += oracle.apply(from, die);
            coverage.barEntries += from == 25;
            coverage.exactOff += from == die;
            coverage.oversizedOff += from < die;
        }
        const auto response = commit(module, selected);
        require(response.status == 200 && response.result == "True", "Legal turn was rejected");
        if (oracle.winner() >= 0) {
            ++coverage.wins[oracle.winner()];
            require(module.request({"search", "20000", "2", "6"}).status == 204,
                    "Module did not see the independent winner");
            require(commit(module, {}).result == "False", "Module accepted a move after terminal play");
            return;
        }
        oracle.turn = 1 - oracle.turn;
    }
    throw std::runtime_error("Test game did not terminate");
}

} // namespace

int main() {
    try {
        verifyProtocol();
        auto module = openKay({});
        Coverage coverage;
        for (unsigned int seed = 1; seed <= 24; ++seed) playGame(*module, seed, coverage);
        require(coverage.wins[0] > 0 && coverage.wins[1] > 0, "No terminal coverage for one side");
        require(coverage.hits > 0 && coverage.barEntries > 0 && coverage.passes > 0,
                "No hit, bar-entry, or pass coverage");
        require(coverage.verifiedBarPriority == 1, "No bar-priority rejection coverage");
        require(coverage.doubles > 0 && coverage.exactOff > 0 && coverage.oversizedOff > 0,
                "No double or bear-off coverage");
        require(coverage.mandatoryHigher > 0 && coverage.mandatoryMaximum > 0 &&
                coverage.shorterGhostTurn == 1, "No mandatory-dice rule or legacy turn coverage");
        std::cout << "Kay PASS, 24 games, winners " << coverage.wins[0] << '/' << coverage.wins[1]
                  << ", hits " << coverage.hits << ", bar entries " << coverage.barEntries
                  << ", passes " << coverage.passes << ", full doubles " << coverage.doubles
                  << ", exact/oversized bear-offs " << coverage.exactOff << '/' << coverage.oversizedOff
                  << ", higher-only " << coverage.mandatoryHigher
                  << ", maximum-use " << coverage.mandatoryMaximum << '\n';
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "Kay FAIL, " << error.what() << '\n';
        return 1;
    }
}
