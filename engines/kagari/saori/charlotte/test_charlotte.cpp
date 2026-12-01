// SPDX-License-Identifier: Apache-2.0
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <bitset>
#include <cstdlib>
#include <iostream>
#include <iterator>
#include <random>
#include <set>
#include <stdexcept>
#include <utility>

using ourin::kagari::saori::Module;
using ourin::kagari::saori::Reply;
using ourin::kagari::saori::openCharlotte;

namespace {

constexpr int width = 9;
constexpr int area = 81;
using Graph = std::array<std::bitset<area>, area>;

void require(bool condition, const char* reason) {
    if (!condition) throw std::runtime_error(reason);
}

std::string squareName(int square) {
    return std::to_string(square % width) + "," + std::to_string(square / width);
}

std::string playerName(int player) {
    return "Player" + std::to_string(player + 1);
}

bool contains(const std::vector<std::string>& values, const std::string& value) {
    return std::find(values.begin(), values.end(), value) != values.end();
}

struct Wall {
    int x;
    int y;
    char direction;

    std::array<std::pair<int, int>, 2> edges() const {
        const auto start = x + width * y;
        if (direction == 'H') return {{{start, start + width}, {start + 1, start + 1 + width}}};
        return {{{start, start + 1}, {start + width, start + width + 1}}};
    }
};

class Oracle {
public:
    explicit Oracle(int playerCount = 2) : count(playerCount) {
        std::fill_n(reserve.begin(), count, count == 2 ? 10 : count == 3 ? 6 : 5);
        if (count == 2) positions[1] = positions[2];
        for (int from = 0; from < area; ++from) {
            for (int to = 0; to < area; ++to) {
                const auto distance = std::abs(from % width - to % width) + std::abs(from / width - to / width);
                graph[from].set(to, distance == 1);
            }
        }
    }

    int count;
    int turn = 0;
    std::array<int, 4> positions = {{76, 36, 4, 44}};
    std::array<int, 4> reserve{};

    bool atGoal(int square, int player) const {
        return lengthToGoal(square, player) == 0;
    }

    int lengthToGoal(int square, int player) const {
        if (player == 0) return square / width;
        if (player == 1 && count > 2) return 8 - square % width;
        if (player == 3) return square % width;
        return 8 - square / width;
    }

    int winner() const {
        for (int id = 0; id < count; ++id) {
            if (atGoal(positions[id], id)) return id + 1;
        }
        return 0;
    }

    std::set<int> destinations() const {
        std::set<int> result;
        const auto origin = positions[turn];
        for (int neighbor = 0; neighbor < area; ++neighbor) {
            if (!graph[origin][neighbor]) continue;
            if (!occupied(neighbor)) {
                result.insert(neighbor);
                continue;
            }

            const auto isHorizontal = origin / width == neighbor / width;
            const auto next = 2 * neighbor - origin;
            const auto sameLine = next >= 0 && next < area &&
                (isHorizontal ? next / width == neighbor / width : next % width == neighbor % width);
            if (sameLine && graph[neighbor][next] && !occupied(next)) {
                result.insert(next);
                continue;
            }
            for (int side = 0; side < area; ++side) {
                if (!graph[neighbor][side] || occupied(side)) continue;
                if (isHorizontal ? side % width == neighbor % width : side / width == neighbor / width) result.insert(side);
            }
        }
        return result;
    }

    bool legal(Wall wall) const {
        if (reserve[turn] == 0 || wall.x < 0 || wall.x > 7 || wall.y < 0 || wall.y > 7) return false;
        for (const auto previous : placed) {
            if (wall.direction != previous.direction && wall.x == previous.x && wall.y == previous.y) return false;
        }

        auto candidate = graph;
        for (const auto& [a, b] : wall.edges()) {
            if (!candidate[a][b]) return false;
            candidate[a].reset(b);
            candidate[b].reset(a);
        }
        for (int id = 0; id < count; ++id) {
            if (!canReach(candidate, id)) return false;
        }
        return true;
    }

    void put(Module& module, Wall wall, bool expected = true) {
        require(legal(wall) == expected, "wall fixture disagrees with the independent graph");
        const auto response = module.request(
            {"put", std::to_string(wall.x), std::to_string(wall.y), std::string(1, wall.direction)});
        require(response.status == 200 && response.result == (expected ? "True" : "False") &&
                response.values.empty(), "wall action wire");
        if (!expected) {
            compare(module);
            return;
        }
        for (const auto& [a, b] : wall.edges()) {
            graph[a].reset(b);
            graph[b].reset(a);
        }
        placed.push_back(wall);
        --reserve[turn];
        turn = (turn + 1) % count;
        compare(module);
    }

    void move(Module& module, int square, bool expected = true) {
        require((destinations().count(square) != 0) == expected, "move fixture disagrees with the independent graph");
        const auto response = module.request(
            {"move", std::to_string(square % width), std::to_string(square / width)});
        require(response.status == 200 && response.result == (expected ? "True" : "False") &&
                response.values.empty(), "move action wire");
        if (!expected) {
            compare(module);
            return;
        }
        positions[turn] = square;
        turn = (turn + 1) % count;
        compare(module);
    }

    void compare(Module& module, bool checkWallLists = false) const {
        std::string expectedBoard;
        for (int square = 0; square < area; ++square) {
            const auto found = std::find(positions.begin(), positions.begin() + count, square);
            expectedBoard += found == positions.begin() + count ? "0," : std::to_string(found - positions.begin() + 1) + ",";
        }
        const auto board = module.request({"board"});
        require(board.status == 200 && board.result == expectedBoard && board.values.empty(), "serialized board");
        const auto current = module.request({"teban"});
        require(current.status == 200 && current.result == playerName(turn) && current.values.empty(), "turn wire");

        const auto position = module.request({"getPlayerPos"});
        const std::vector<std::string> coordinates{std::to_string(positions[turn] % width),
                                                   std::to_string(positions[turn] / width)};
        require(position.status == 200 && position.result.empty() && position.values == coordinates, "x and y value split");

        const auto finish = module.request({"isGameOver"});
        const auto won = winner();
        const auto values = won > 0 ? std::vector<std::string>{playerName(won - 1)} : std::vector<std::string>{};
        require(finish.status == 200 && finish.result == (won > 0 ? "True" : "False") &&
                finish.values == values, "winner matches independently computed edge");

        const auto moves = module.request({"genMoves"});
        std::set<std::string> expectedMoves;
        for (const auto square : destinations()) expectedMoves.insert(squareName(square));
        require(moves.status == 200 && moves.result == std::to_string(moves.values.size()), "move count");
        require(std::set<std::string>(moves.values.begin(), moves.values.end()) == expectedMoves, "legal moves");

        compareWalls(module, 'H', false);
        compareWalls(module, 'V', false);
        if (checkWallLists) {
            compareWalls(module, 'H', true);
            compareWalls(module, 'V', true);
        }
    }

private:
    Graph graph;
    std::vector<Wall> placed;

    bool occupied(int square) const {
        return std::find(positions.begin(), positions.begin() + count, square) != positions.begin() + count;
    }

    bool canReach(const Graph& route, int player) const {
        std::bitset<area> frontier;
        frontier.set(positions[player]);
        auto reached = frontier;
        while (frontier.any()) {
            std::bitset<area> discovered;
            for (int square = 0; square < area; ++square) {
                if (!frontier[square]) continue;
                if (atGoal(square, player)) return true;
                discovered |= route[square];
            }
            frontier = discovered & ~reached;
            reached |= frontier;
        }
        return false;
    }

    void compareWalls(Module& module, char orientation, bool available) const {
        std::vector<std::string> coordinates;
        for (int y = 0; y < 8; ++y) {
            for (int x = 0; x < 8; ++x) {
                const auto match = available ? legal({x, y, orientation}) :
                    std::any_of(placed.begin(), placed.end(), [&](Wall wall) {
                        return wall.x == x && wall.y == y && wall.direction == orientation;
                    });
                if (match) coordinates.push_back(std::to_string(x) + "," + std::to_string(y));
            }
        }
        const auto result = module.request({std::string(available ? "puttable" : "get") + orientation + "Bar"});
        require(result.status == 200 && result.result == std::to_string(coordinates.size()) &&
                result.values == coordinates, "wall count and row-major order");
    }
};

Oracle begin(Module& module, int players) {
    const auto init = module.request({"init", std::to_string(players)});
    require(init.status == 204 && init.result.empty() && init.values.empty(), "init acknowledgement");
    Oracle oracle(players);
    oracle.compare(module, true);
    return oracle;
}

void movementAndWalls(Module& module) {
    auto oracle = begin(module, 2);
    auto separate = openCharlotte("/other/ghost");
    Oracle{}.compare(*separate);
    require(module.request({"genMoves"}).values == std::vector<std::string>{"3,8", "5,8", "4,7"},
            "left, right, up order on the first move");
    require(module.request({"move", "x", "3"}).status == 400 && module.request({"put", "4", "4", "?"}).status == 400,
            "malformed action");
    oracle.move(module, 4, false);
    for (int round = 1; round <= 3; ++round) {
        oracle.move(module, 4 + width * (8 - round));
        oracle.move(module, 4 + width * round);
    }
    oracle.move(module, 4 + width * 4);
    require(contains(module.request({"genMoves"}).values, "4,5"), "straight jump");
    oracle.put(module, {4, 2, 'H'});
    require(module.request({"genMoves"}).values == std::vector<std::string>{"3,4", "5,4", "3,3", "5,3", "4,5"},
            "closed straight jump enables ordered diagonals");
    oracle.move(module, 4 + width * 2, false);
    oracle.move(module, 3 + width * 3);
    Oracle{}.compare(*separate);

    oracle = begin(module, 2);
    oracle.put(module, {3, 6, 'H'});
    oracle.put(module, {4, 6, 'H'}, false);
    oracle.put(module, {3, 6, 'V'}, false);
    oracle.put(module, {2, 7, 'V'});
    oracle.put(module, {4, 7, 'V'}, false);
    require(!contains(module.request({"puttableVBar"}).values, "4,7"), "wall list omits total enclosure");
    oracle.compare(module, true);
}

void wallAllotment(Module& module) {
    for (const int count : {2, 3, 4}) {
        auto oracle = begin(module, count);
        const auto total = oracle.reserve[0] * count;
        for (int repeat = 0; repeat < total; ++repeat) {
            oracle.put(module, {2 * (repeat % 4), repeat / 4, 'H'});
        }
        const auto exhausted = module.request({"puttableVBar"});
        require(exhausted.status == 200 && exhausted.result == "0" && exhausted.values.empty(), "all walls spent");
        oracle.put(module, {0, 6, 'V'}, false);
        oracle.compare(module, true);
    }
}

void terminalCounterexampleAndAllWins(Module& module) {
    const auto legacyFour = begin(module, 4);
    require(legacyFour.positions[1] % width == 0 && !legacyFour.atGoal(legacyFour.positions[3], 3),
            "the original DLL tests Player 2's left-edge pawn as Player 4");
    require(module.request({"isGameOver"}).result == "False", "the starting four-player board must remain playable");

    for (const int count : {2, 3, 4}) {
        for (int target = 0; target < count; ++target) {
            auto oracle = begin(module, count);
            int steps = 0;
            while (oracle.winner() == 0 && steps < count * 20) {
                const auto moves = oracle.destinations();
                require(!moves.empty(), "scripted race has a move");
                int chosen = 0;
                if (oracle.turn == target) {
                    chosen = *std::min_element(moves.begin(), moves.end(), [&](int a, int b) {
                        return oracle.lengthToGoal(a, target) < oracle.lengthToGoal(b, target);
                    });
                } else {
                    const bool verticalGoal = count == 2 || oracle.turn == 0 || oracle.turn == 2;
                    const auto edge = oracle.positions[oracle.turn] / (verticalGoal ? width : 1) % width;
                    const auto span = oracle.positions[oracle.turn] / (verticalGoal ? 1 : width) % width;
                    const auto next = span == 1 ? 2 : span - 1;
                    chosen = verticalGoal ? edge * width + next : next * width + edge;
                }
                oracle.move(module, chosen);
                ++steps;
            }
            require(oracle.winner() == target + 1, "every active pawn can win at its own opposite edge");
            if (count == 3 && target == 2) {
                require(oracle.positions[1] / width != 8 && oracle.positions[2] / width == 8,
                        "original Player 3 bottom-edge check would miss this win because it tests Player 2");
                require(module.request({"isGameOver"}).values == std::vector<std::string>{"Player3"},
                        "third player wins immediately on reaching the bottom edge");
            }
            require(module.request({"search", "2"}).status == 204, "no CPU action after victory");
        }
    }
}

bool commitSearch(Module& module, Oracle& oracle, const Reply& action) {
    require(action.status == 200 && !action.values.empty(), "CPU response");
    const auto& coordinate = action.values[0];
    require(coordinate.size() == 3 && coordinate[1] == ',' &&
            coordinate[0] >= '0' && coordinate[0] <= '8' &&
            coordinate[2] >= '0' && coordinate[2] <= '8', "CPU board coordinate");
    const int x = coordinate[0] - '0';
    const int y = coordinate[2] - '0';
    if (action.result == "move") {
        require(action.values.size() == 1, "CPU move has one value");
        oracle.move(module, x + width * y);
        return false;
    }
    require(action.result == "put" && action.values.size() == 2 &&
            (action.values[1] == "H" || action.values[1] == "V"), "CPU wall orientation");
    oracle.put(module, {x, y, action.values[1][0]});
    return true;
}

void legalSearch(Module& module) {
    auto defense = begin(module, 2);
    for (int round = 1; round <= 7; ++round) {
        defense.move(module, 76 - round % 2);
        defense.move(module, 4 + width * round);
    }
    const auto defensiveWall = module.request({"search", "2"});
    defense.compare(module, true);
    require(commitSearch(module, defense, defensiveWall), "CPU can place a wall to prevent an immediate loss");
    const auto opponentChoices = defense.destinations();
    require(std::none_of(opponentChoices.begin(), opponentChoices.end(), [&](int square) {
        return defense.atGoal(square, defense.turn);
    }), "defensive wall removes the opponent's immediate win");

    std::mt19937 random(0x5e75);
    for (const int count : {2, 3, 4}) {
        auto oracle = begin(module, count);
        int steps = 0;
        while (oracle.winner() == 0 && steps < 90) {
            if (steps % 3 == 1) {
                const auto moves = oracle.destinations();
                require(!moves.empty(), "independent move candidates remain available");
                auto move = moves.begin();
                std::advance(move, random() % moves.size());
                oracle.move(module, *move);
            } else {
                const auto advice = module.request({"search", steps % 2 == 0 ? "2" : "1"});
                oracle.compare(module, steps % 9 == 0);
                commitSearch(module, oracle, advice);
            }
            ++steps;
        }
    }
}

} // namespace

int main() {
    try {
        auto module = openCharlotte({});
        movementAndWalls(*module);
        wallAllotment(*module);
        terminalCounterexampleAndAllWins(*module);
        legalSearch(*module);
        std::cout << "Charlotte ordered wire, graph legality, jumps, wall quotas, CPU actions and all nine winners passed\n";
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
