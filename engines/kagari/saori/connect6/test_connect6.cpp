// SPDX-License-Identifier: MIT
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <iostream>
#include <random>
#include <stdexcept>
#include <string>
#include <vector>

using ourin::kagari::saori::Module;
using ourin::kagari::saori::openConnect6;

namespace {

constexpr int boardWidth = 15;
constexpr int cells = boardWidth * boardWidth;

void require(bool success, const char* explanation) {
    if (!success) throw std::runtime_error(explanation);
}

std::string coordinate(int position) {
    return std::to_string(position % boardWidth) + "," + std::to_string(position / boardWidth);
}

std::string boardWire(const std::array<int, cells>& board) {
    std::string result;
    for (const int cell : board) {
        result += static_cast<char>('0' + cell);
        result += ',';
    }
    return result;
}

// Check independently of the bitset search engine, by following four directions
// from the last played stone and stopping at the first unrelated board cell.
bool hasSix(const std::array<int, cells>& board, int position) {
    constexpr std::array<std::array<int, 2>, 4> directions{{{1, 0}, {0, 1}, {1, 1}, {1, -1}}};
    const int color = board[position];
    for (const auto& direction : directions) {
        int length = 1;
        for (const int sign : {-1, 1}) {
            int x = position % boardWidth + sign * direction[0];
            int y = position / boardWidth + sign * direction[1];
            while (x >= 0 && x < boardWidth && y >= 0 && y < boardWidth && board[y * boardWidth + x] == color) {
                ++length;
                x += sign * direction[0];
                y += sign * direction[1];
            }
        }
        if (length >= 6) return true;
    }
    return false;
}

int colorAt(int ply) {
    // Black opens with a single stone. Subsequent turns have two stones.
    return ply % 4 == 1 || ply % 4 == 2 ? 2 : 1;
}

const char* colorName(int color) {
    return color == 1 ? "Black" : "White";
}

void put(Module& module, int position) {
    const auto result = module.request({"put", std::to_string(position % boardWidth), std::to_string(position / boardWidth)});
    require(result.status == 200 && result.result == "true", "legal stone rejected");
}

int availableSearch(Module& module) {
    const auto hit = module.request({"search", "10000"});
    require(hit.status == 200 && hit.values.size() == 2, "search failed or misplaced its values");
    const int position = std::stoi(hit.result);
    require(position >= 0 && position < cells && hit.values[0] == coordinate(position), "invalid search coordinate");
    const auto parsed = std::stoi(hit.values[1]);
    require(std::to_string(parsed) == hit.values[1], "invalid score");
    return position;
}

void lifecycle() {
    auto a = openConnect6("/does/not/need/to/exist");
    auto b = openConnect6("/other/ghost");
    require(a->request({}).status == 204, "empty request did not return no content");
    require(a->request({"init"}).status == 200, "init failed");
    require(a->request({"board"}).result == boardWire({}), "wrong board wire format");
    require(a->request({"teban"}).result == "Black", "wrong opening side");
    const auto hits = a->request({"genHits"});
    require(hits.result == "225" && hits.values.size() == 225, "opening did not expose all empty cells");
    for (int index = 0; index < cells; ++index)
        require(hits.values[index] == coordinate(index), "moves did not retain source order");
    put(*a, 112);
    require(b->request({"board"}).result == boardWire({}), "another ghost shared the changed board");
    require(a->request({"teban"}).result == "White", "wrong side after opening");
    put(*a, 224);
    require(a->request({"teban"}).result == "White", "two-stone turn ended early");
    put(*a, 223);
    require(a->request({"teban"}).result == "Black", "two-stone turn failed to end");

    const auto prior = a->request({"board"}).result;
    for (const auto& request : std::vector<std::vector<std::string>>{
        {"put"}, {"put", "7", "7"}, {"put", "15", "0"}, {"put", "0", "-1"},
        {"put", "not-a-number", "0"}, {"put", "999999999999999999999", "0"}}) {
        require(a->request(request).status == 400, "invalid stone accepted");
        require(a->request({"board"}).result == prior, "illegal stone modified the board");
    }
    const int found = availableSearch(*a);
    require(a->request({"board"}).result == prior && prior[found * 2] == '0', "search changed the board or used an occupied cell");
    require(a->request({"init"}).status == 200 && a->request({"board"}).result == boardWire({}), "reset did not clear the board");
}

void lineWin(int first, int step) {
    auto module = openConnect6({});
    constexpr std::array<int, 6> white{12, 44, 28, 41, 132, 111};
    std::array<int, cells> board{};
    int blackIndex = 0, whiteIndex = 0;
    for (int ply = 0; ply < 12; ++ply) {
        const int color = colorAt(ply);
        const int index = color == 1 ? first + step * blackIndex++ : white[whiteIndex++];
        put(*module, index);
        board[index] = color;
        require(hasSix(board, index) == (ply == 11), "test line or distractor is incorrect");
        require(module->request({"board"}).result == boardWire(board), "wrong board after directed move");
        const auto result = module->request({"isGameOver"});
        require(result.result == (ply == 11 ? "True" : "False"), "wrong game-over flag");
        require(result.values == std::vector<std::string>{ply == 11 ? "Black" : "Continue"}, "wrong winner");
    }
    const auto prior = module->request({"board"}).result;
    require(module->request({"put", "0", "0"}).status == 400, "terminal game accepted extra move");
    require(module->request({"search", "10000"}).status == 204, "terminal game suggests a move");
    require(module->request({"board"}).result == prior, "terminal operation altered the board");
}

void fullMatch(bool useSearch, unsigned seed) {
    auto module = openConnect6({});
    std::mt19937 generator(seed);
    std::array<int, cells> board{};
    for (int ply = 0; ply < cells; ++ply) {
        const int color = colorAt(ply);
        require(module->request({"teban"}).result == colorName(color), "property: wrong active color");
        const auto hits = module->request({"genHits"});
        require(hits.result == std::to_string(cells - ply) && hits.values.size() == static_cast<size_t>(cells - ply),
                "property: wrong legal move count");
        std::vector<int> choices;
        for (int index = 0; index < cells; ++index)
            if (board[index] == 0) choices.push_back(index);
        for (size_t i = 0; i < choices.size(); ++i)
            require(hits.values[i] == coordinate(choices[i]), "property: legal moves differ from empty cells");

        const int position = useSearch ? availableSearch(*module)
            : choices[std::uniform_int_distribution<size_t>(0, choices.size() - 1)(generator)];
        require(board[position] == 0, "property: search chose an occupied cell");
        require(module->request({"board"}).result == boardWire(board), "property: search placed an unsolicited stone");
        put(*module, position);
        board[position] = color;
        require(module->request({"board"}).result == boardWire(board), "property: board differs from accepted placements");
        const auto result = module->request({"isGameOver"});
        const bool win = hasSix(board, position);
        const bool full = ply + 1 == cells;
        const std::string expected = full ? "Draw" : win ? colorName(color) : "Continue";
        require(result.result == (win || full ? "True" : "False") && result.values == std::vector<std::string>{expected},
                "property: terminal status differs from independent rules");
        if (win || full) {
            if (useSearch) std::cout << "Mio self-play: " << (ply + 1) << " moves, " << expected << '\n';
            return;
        }
    }
    throw std::runtime_error("match did not terminate");
}

} // namespace

int main() {
    try {
        lifecycle();
        lineWin(5 * boardWidth + 1, 1);
        lineWin(1 * boardWidth + 1, boardWidth);
        lineWin(2 * boardWidth + 2, boardWidth + 1);
        lineWin(4 * boardWidth + 10, boardWidth - 1);
        for (unsigned seed = 1; seed <= 16; ++seed) fullMatch(false, seed);
        const auto started = std::chrono::steady_clock::now();
        fullMatch(true, 0);
        std::cout << "Connect6 unit cases and 17 complete matches passed in "
                  << std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count()
                  << " seconds of self-play\n";
    } catch (const std::exception& error) {
        std::cerr << "Connect6 FAIL: " << error.what() << '\n';
        return 1;
    }
}
