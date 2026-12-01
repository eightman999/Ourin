#include "../module.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <iostream>
#include <random>
#include <stdexcept>

using ourin::kagari::saori::Module;
using ourin::kagari::saori::Reply;
using ourin::kagari::saori::openCocoa;

namespace {

constexpr int width = 8;
constexpr int cells = width * width;
constexpr int black = 1;
constexpr int white = 2;

void require(bool success, const char* description) {
    if (!success) throw std::runtime_error(description);
}

std::string coordinate(int square) {
    return std::to_string(square % width) + "," + std::to_string(square / width);
}

// Independent grid oracle. Scan out from the proposed placement, collecting
// the intervening squares only when this ray finishes on a matching stone.
struct Grid {
    std::array<int, cells> board{};

    Grid() {
        board[28] = board[35] = black;
        board[27] = board[36] = white;
    }

    std::vector<int> captures(int square, int side) const {
        if (board[square] != 0) return {};
        std::vector<int> captured;
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                if (dx == 0 && dy == 0) continue;
                const auto before = captured.size();
                int x = square % width + dx;
                int y = square / width + dy;
                while (x >= 0 && x < width && y >= 0 && y < width) {
                    const int index = x + width * y;
                    if (board[index] == side) break;
                    if (board[index] == 0) break;
                    captured.push_back(index);
                    x += dx;
                    y += dy;
                }
                if (x < 0 || x >= width || y < 0 || y >= width || board[x + width * y] != side) {
                    captured.resize(before);
                }
            }
        }
        return captured;
    }

    void play(int square, int color) {
        const auto flipped = captures(square, color);
        require(!flipped.empty(), "oracle received an illegal move");
        for (const int index : flipped) board[index] = color;
        board[square] = color;
    }

    std::vector<int> moves(int color) const {
        std::vector<int> legal;
        for (int square = 0; square < cells; ++square) {
            if (!captures(square, color).empty()) legal.push_back(square);
        }
        return legal;
    }

    int count(int color) const {
        return static_cast<int>(std::count(board.begin(), board.end(), color));
    }

    std::string csv() const {
        std::string text;
        for (const int color : board) {
            if (!text.empty()) text += ',';
            text += static_cast<char>('0' + color);
        }
        return text;
    }
};

Reply call(Module& module, const std::vector<std::string>& input) {
    const auto reply = module.request(input);
    require(reply.status == 200, "documented request failed");
    return reply;
}

void put(Module& module, int square) {
    call(module, {"put", std::to_string(square % width), std::to_string(square / width)});
}

int checkedMove(const Reply& response, const std::vector<int>& legal) {
    require(response.values.size() == 2 && response.result == response.values[0], "wrong search response fields");
    const auto score = std::stoi(response.values[1]);
    require(response.values[1] == std::to_string(score), "score is not an integer");
    const auto found = std::find_if(legal.begin(), legal.end(), [&](int square) {
        return response.result == coordinate(square);
    });
    require(found != legal.end(), "search returned an illegal square");
    return *found;
}

void opening() {
    const auto module = openCocoa({});
    const auto separate = openCocoa({});
    require(module->request({}).status == 204, "empty execute should be no content");
    call(*module, {"init"});
    const auto initial = call(*module, {"board"}).result;
    require(initial == Grid().csv(), "initial colors or board order");
    require(call(*module, {"teban"}).result == "Black", "initial color should be black");
    const auto opening = call(*module, {"genMoves"});
    require(opening.result == "4" && opening.values == std::vector<std::string>{"3,2", "2,3", "5,4", "4,5"},
            "opening moves do not match C4/D3/E6/F5");
    require(call(*module, {"isPass"}).result == "False", "black should not pass");
    for (const auto& invalid : std::vector<std::vector<std::string>>{
        {"pass"}, {"put"}, {"put", "0", "0"}, {"put", "3", "3"}, {"put", "8", "0"}, {"put", "-1", "7"},
        {"put", "2", "3x"}, {"put", "9999999999999999999", "3"}, {"put", "2", "3", "extra"},
        {"move"}, {"move", ""}, {"move", "0"}, {"move", "inf"}, {"move", "NaN"}, {"move", "9abc"},
    }) {
        require(module->request(invalid).status == 400, "malformed operation accepted");
        require(call(*module, {"board"}).result == initial, "malformed operation changed board");
        require(call(*module, {"teban"}).result == "Black", "malformed operation changed turn");
    }
    Grid grid;
    put(*module, 26); // C4
    grid.play(26, black);
    const auto after = call(*module, {"board"}).result;
    require(after == grid.csv() && grid.count(black) == 4 && grid.count(white) == 1, "C4 should flip D4");
    require(call(*module, {"teban"}).result == "White", "white should follow black's move");
    require(call(*module, {"genMoves"}).values == std::vector<std::string>{"2,2", "4,2", "2,4"},
            "white's first replies do not match the rules sample");
    const auto started = std::chrono::steady_clock::now();
    const auto first = call(*module, {"move", "9"});
    const auto elapsed = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started);
    checkedMove(first, grid.moves(white));
    const auto again = call(*module, {"move", "9.0"});
    require(first.result == again.result && first.values == again.values, "search was not deterministic");
    checkedMove(call(*module, {"move", "1e+100"}), grid.moves(white));
    require(call(*module, {"board"}).result == after, "search changed the board");
    require(call(*module, {"teban"}).result == "White", "search changed the turn");
    require(call(*separate, {"board"}).result == initial, "module instances share state");
    call(*module, {"init"});
    require(call(*module, {"board"}).result == initial && call(*module, {"teban"}).result == "Black", "reset incomplete");
    std::cout << "depth 9 opening reply in " << elapsed.count() << " ms\n";
}

void earlyFinish() {
    const auto module = openCocoa({});
    Grid grid;
    // Both players can be unable to move long before the board fills.
    int side = black;
    for (const int square : {44, 45, 26, 34, 42, 20, 12, 43, 46}) {
        put(*module, square);
        grid.play(square, side);
        side = 3 - side;
        require(call(*module, {"board"}).result == grid.csv(), "early-finish board mismatch");
    }
    require(grid.count(0) == 51 && grid.moves(black).empty() && grid.moves(white).empty(), "invalid early-finish fixture");
    require(call(*module, {"isPass"}).result == "False", "must report end instead of pass");
    const auto end = call(*module, {"isGameOver"});
    require(end.result == "True" && end.values == std::vector<std::string>{"13", "0"}, "wrong early finish");
    require(module->request({"pass"}).status == 400, "early finish permitted a pass");
}

// Exhaustively solve late positions without the production scoring, alpha-beta
// pruning, or work limit. Compare the margin of the returned legal move.
int exactMargin(Grid grid, int side, bool alreadyPassed = false) {
    const auto moves = grid.moves(side);
    const int other = 3 - side;
    if (moves.empty()) {
        if (alreadyPassed) return grid.count(side) - grid.count(other);
        return -exactMargin(grid, other, true);
    }
    int best = -cells;
    for (const int square : moves) {
        auto after = grid;
        after.play(square, side);
        best = std::max(best, -exactMargin(after, other));
    }
    return best;
}

void generatedGames() {
    std::mt19937 rng(914);
    int positions = 0;
    int passes = 0;
    int exactSearches = 0;
    for (int game = 0; game < 64; ++game) {
        const auto module = openCocoa({});
        Grid grid;
        int side = black;
        int movesPlayed = 0;
        int turns = 0;
        for (;;) {
            const int other = 3 - side;
            const auto moves = grid.moves(side);
            const auto opposingMoves = grid.moves(other);
            const bool terminal = moves.empty() && opposingMoves.empty();
            const auto generated = call(*module, {"genMoves"});
            const auto pass = call(*module, {"isPass"});
            const auto end = call(*module, {"isGameOver"});
            ++positions;
            require(++turns <= 2 * cells, "game did not terminate");
            require(call(*module, {"board"}).result == grid.csv(), "board differs from grid oracle");
            require(call(*module, {"teban"}).result == (side == black ? "Black" : "White"), "incorrect side");
            require(generated.result == std::to_string(moves.size()) && generated.values.size() == moves.size(),
                    "move count differs from grid oracle");
            for (std::size_t i = 0; i < moves.size(); ++i) {
                require(generated.values[i] == coordinate(moves[i]), "generated moves differ from grid oracle");
            }
            require(pass.result == (moves.empty() && !terminal ? "True" : "False"), "incorrect mandatory pass flag");
            require(end.result == (terminal ? "True" : "False"), "incorrect terminal flag");
            if (terminal) {
                const auto counts = std::vector<std::string>{std::to_string(grid.count(black)), std::to_string(grid.count(white))};
                require(end.values == counts, "wrong terminal stone counts");
                require(module->request({"move", "9"}).status == 204, "terminal game chose a move");
                require(module->request({"pass"}).status == 400, "terminal game accepted a pass");
                break;
            }
            require(end.values.empty(), "nonterminal response has stone counts");

            if (moves.empty()) {
                ++passes;
                require(module->request({"move", "9"}).status == 204, "forced pass chose a move");
                call(*module, {"pass"});
            } else {
                int square = moves[rng() % moves.size()];
                if (grid.count(0) == 5) {
                    square = checkedMove(call(*module, {"move", "9"}), moves);
                    auto after = grid;
                    after.play(square, side);
                    require(-exactMargin(after, other) == exactMargin(grid, side), "late search missed optimal margin");
                    ++exactSearches;
                }
                put(*module, square);
                grid.play(square, side);
                require(grid.count(black) + grid.count(white) == 4 + ++movesPlayed, "stone count conservation");
            }
            side = other;
        }
    }
    std::cout << "64 games, " << positions << " positions, " << passes << " passes, "
              << exactSearches << " exhaustively solved moves" << std::endl;
    require(passes > 0 && exactSearches > 0, "rules coverage is incomplete");
}

} // namespace

int main() {
    opening();
    earlyFinish();
    generatedGames();
}
