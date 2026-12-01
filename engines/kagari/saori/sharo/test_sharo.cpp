// SPDX-License-Identifier: Apache-2.0
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <cmath>

#include <iostream>
#include <random>
#include <stdexcept>
#include <string>
#include <vector>

using ourin::kagari::saori::Module;
using ourin::kagari::saori::openSharo;

namespace {

constexpr int width = 15;
constexpr int area = width * width;

void require(bool condition, const char* reason) {
    if (!condition) throw std::runtime_error(reason);
}

std::string coordinate(int position) {
    return std::to_string(position % width) + "," + std::to_string(position / width);
}

struct Rules {
    std::array<int, area> board{};
    int turn = 1;

    bool containsFive(int color) const {
        // Enumerate fixed windows without borrowing the production run scanner.
        for (int row = 0; row < width; ++row) {
            for (int col = 0; col < width; ++col) {
                const auto start = row * width + col;
                if (col <= width - 5 && allMatch(start, 1, color)) return true;
                if (row > width - 5) continue;
                if (allMatch(start, width, color)) return true;
                if (col <= width - 5 && allMatch(start, width + 1, color)) return true;
                if (col >= 4 && allMatch(start, width - 1, color)) return true;
            }
        }
        return false;
    }

    std::string winner() const {
        if (containsFive(1)) return "Black";
        if (containsFive(2)) return "White";
        return emptySquares().empty() ? "Draw" : "";
    }

    std::vector<int> emptySquares() const {
        std::vector<int> squares;
        for (int index = 0; index < area; ++index) {
            if (board[index] == 0) squares.push_back(index);
        }
        return squares;
    }

    void compare(Module& module) const {
        std::string expectedBoard;
        for (const auto stone : board) expectedBoard += std::to_string(stone) + ",";
        const auto encoded = module.request({"board"});
        require(encoded.status == 200 && encoded.result == expectedBoard && encoded.values.empty(), "board wire content");

        const auto side = module.request({"teban"});
        require(side.status == 200 && side.result == (turn == 1 ? "Black" : "White") && side.values.empty(), "alternating turn");

        const auto empty = emptySquares();
        const auto moves = module.request({"genHits"});
        require(moves.status == 200 && moves.result == std::to_string(empty.size()) &&
                moves.values.size() == empty.size(), "legal move count");
        for (std::size_t i = 0; i < empty.size(); ++i) {
            require(moves.values[i] == coordinate(empty[i]), "legal move row-major order");
        }

        const auto terminal = winner();
        const auto status = module.request({"isGameOver"});
        require(status.status == 200, "game status code");
        require(status.result == (terminal.empty() ? "False" : "True"), "terminal result");
        const auto expectedValues = terminal.empty() ? std::vector<std::string>{} : std::vector<std::string>{terminal};
        require(status.values == expectedValues, "winner response");
    }

    void put(Module& module, int x, int y) {
        const bool legal = x >= 0 && x < width && y >= 0 && y < width && board[y * width + x] == 0;
        const auto response = module.request({"put", std::to_string(x), std::to_string(y)});
        require(response.status == 200 && response.result == (legal ? "True" : "False") &&
                response.values.empty(), "numeric put result");
        if (legal) board[y * width + x] = turn;
        turn = 3 - turn;
        compare(module);
    }

private:
    bool allMatch(int start, int step, int color) const {
        for (int count = 0; count < 5; ++count) {
            if (board[start + count * step] != color) return false;
        }
        return true;
    }
};

Rules reset(Module& module) {
    const auto response = module.request({"init"});
    require(response.status == 204 && response.result.empty() && response.values.empty(), "init acknowledgement");
    Rules rules;
    rules.compare(module);
    return rules;
}

int search(Module& module, const Rules& rules, const std::string& budget) {
    const auto best = module.request({"search", budget});
    const auto moves = module.request({"genHits"});
    require(best.status == 200 && best.values.size() == 2 && best.result == best.values[0], "search response fields");
    const auto reported = std::find(moves.values.begin(), moves.values.end(), best.result);
    require(reported != moves.values.end(), "nonmutating search found a legal move");
    std::size_t end = 0;
    const auto score = std::stod(best.values[1], &end);
    require(std::isfinite(score) && end == best.values[1].size(), "numeric evaluation");
    rules.compare(module);
    return rules.emptySquares()[static_cast<std::size_t>(reported - moves.values.begin())];
}

void turnAndIsolation(Module& module) {
    auto rules = reset(module);
    auto second = openSharo("/other/ghost");
    Rules{}.compare(*second);
    require(module.request({}).status == 204 && module.request({"not-a-command"}).status == 204, "unsupported input");
    require(module.request({"put", "7", "x"}).status == 400 && module.request({"put", "7"}).status == 400,
            "malformed coordinates");
    require(module.request({"search", "overflow"}).status == 400, "malformed search budget");
    rules.compare(module);
    rules.put(module, 7, 7);
    rules.put(module, 7, 7);
    rules.put(module, -1, 0);
    rules.put(module, 0, 15);
    rules.put(module, 7, 8);
    Rules{}.compare(*second);
    reset(module);
}

void linesAndOverlines(Module& module) {
    constexpr std::array<std::array<int, 4>, 4> axes = {{{0, 0, 1, 0}, {14, 0, 0, 1},
                                                        {10, 10, 1, 1}, {14, 10, -1, 1}}};
    for (const auto& axis : axes) {
        auto rules = reset(module);
        for (int step = 0; step < 5; ++step) {
            rules.put(module, axis[0] + step * axis[2], axis[1] + step * axis[3]);
            if (step < 4) rules.put(module, step * 2, 8);
        }
        require(rules.winner() == "Black", "exact five in each direction");
    }

    for (const int color : {1, 2}) {
        auto rules = reset(module);
        constexpr std::array<int, 6> order = {{2, 3, 4, 6, 7, 5}};
        for (std::size_t i = 0; i < order.size(); ++i) {
            const auto scatterX = static_cast<int>(i) * 2;
            if (color == 2) rules.put(module, scatterX, 12);
            rules.put(module, order[i], 7);
            if (i + 1 != order.size()) {
                require(rules.winner().empty(), "no five before the gap is filled");
                if (color == 1) rules.put(module, scatterX, 12);
            }
        }
        require(rules.winner() == (color == 1 ? "Black" : "White"), "six-in-a-row is a win");
    }
}

void plainFiveAndDraw(Module& module) {
    const std::array<std::array<int, 2>, 6> stones = {{{6, 7}, {8, 7}, {7, 6}, {7, 8}, {5, 7}, {7, 5}}};
    for (const int existing : {4, 6}) {
        auto rules = reset(module);
        for (int i = 0; i < existing; ++i) {
            rules.put(module, stones[i][0], stones[i][1]);
            rules.put(module, i * 2, 0);
        }
        rules.put(module, 7, 7);
        require(rules.winner().empty(), "intersecting open threats are legal");
    }

    auto rules = reset(module);
    std::array<std::vector<int>, 2> alternating;
    for (int index = 0; index < area; ++index) {
        // Every line has at most two consecutive stones of the same color.
        const auto side = ((index % width + 2 * (index / width)) % 4) < 2 ? 0 : 1;
        alternating[side].push_back(index);
    }
    for (int step = 0; step < area; ++step) {
        const auto position = alternating[step % 2][step / 2];
        rules.put(module, position % width, position / width);
        if (step + 1 < area) require(rules.winner().empty(), "mixed-color full-board draw fixture");
    }
    require(rules.winner() == "Draw", "last empty square ended in a draw");
    require(module.request({"search", "10000"}).status == 204, "no search result on a full board");
}

void cpuAndRandomGames(Module& module) {
    auto rules = reset(module);
    const auto defaultSearch = module.request({"search"});
    require(defaultSearch.status == 200 && defaultSearch.result == defaultSearch.values.at(0), "default search budget");
    for (int col = 0; col < 4; ++col) {
        rules.put(module, col, 0);
        if (col < 3) rules.put(module, col * 2, 12);
    }
    require(search(module, rules, "10000") == 4, "white blocks the sole immediate black win");
    rules.put(module, 6, 12);
    require(search(module, rules, "20000") == 4, "black takes the immediate win");

    std::mt19937 random(0x9527);
    for (int game = 0; game < 20; ++game) {
        rules = reset(module);
        int turn = 0;
        while (rules.winner().empty()) {
            auto available = rules.emptySquares();
            const auto choice = turn % 7 == 0 ? search(module, rules, turn == 0 ? "0" : "20000")
                                                : available[random() % available.size()];
            rules.put(module, choice % width, choice / width);
            ++turn;
        }
        require(turn >= 9 && turn <= area, "completed legal game length");
    }
}

} // namespace

int main() {
    try {
        auto module = openSharo({});
        turnAndIsolation(*module);
        linesAndOverlines(*module);
        plainFiveAndDraw(*module);
        cpuAndRandomGames(*module);
        std::cout << "Sharo wire, 4 directions, both overlines, legal double threats, draw, CPU and 20 seeded games passed\n";
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
