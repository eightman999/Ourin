// SPDX-License-Identifier: Apache-2.0
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <charconv>
#include <mutex>
#include <optional>

namespace ourin::kagari::saori {
namespace {

constexpr int homeLimit = 6;
constexpr int checkerCount = 15;
constexpr int bar = 25;
constexpr int defaultSearchBudget = 5'000;
constexpr int maximumSearchBudget = 100'000;

using Points = std::array<int, bar + 1>;
using Board = std::array<Points, 2>;

struct Move {
    int from = 0;
    int die = 0;
};

struct Turn {
    std::array<Move, 4> moves{};
    int count = 0;
};

Board initialBoard() {
    Points points{};
    points[6] = points[13] = 5;
    points[8] = 3;
    points[24] = 2;
    return {points, points};
}

std::optional<int> decimal(std::string_view argument) {
    if (argument.empty()) return std::nullopt;
    int number = 0;
    const auto end = argument.data() + argument.size();
    const auto parsed = std::from_chars(argument.data(), end, number);
    if (parsed.ec != std::errc{} || parsed.ptr != end) return std::nullopt;
    return number;
}

bool gameOver(const Board& board) {
    return board[0][0] == checkerCount || board[1][0] == checkerCount;
}

bool legal(const Board& board, int player, Move move) {
    const auto& own = board[player];
    if (own[move.from] == 0 || (own[bar] > 0 && move.from != bar)) return false;
    const auto destination = move.from - move.die;
    if (destination > 0) return board[1 - player][bar - destination] < 2;

    if (std::any_of(own.begin() + homeLimit + 1, own.end(), [](int count) { return count > 0; })) {
        return false;
    }
    if (destination == 0) return true;
    return std::none_of(own.begin() + move.from + 1, own.begin() + homeLimit + 1,
                        [](int count) { return count > 0; });
}

void play(Board& board, int player, Move move) {
    const auto destination = std::max(0, move.from - move.die);
    auto& own = board[player];
    --own[move.from];
    ++own[destination];
    if (destination == 0) return;

    auto& opponent = board[1 - player];
    const auto oppositePoint = bar - destination;
    if (opponent[oppositePoint] == 1) {
        opponent[oppositePoint] = 0;
        ++opponent[bar];
    }
}

int positionScore(const Points& points) {
    int score = points[0] * 4;
    for (int point = 1; point <= bar; ++point) {
        score -= points[point] * point * 10;
        if (point <= homeLimit && points[point] >= 2) score += 7 - point;
    }
    return score;
}

constexpr int winningScore = 10'000;

int evaluate(const Board& board, int player) {
    if (board[player][0] == checkerCount) return winningScore;
    return positionScore(board[player]) - positionScore(board[1 - player]);
}

double estimate(int score) {
    if (score == winningScore) return 1.0;
    return std::clamp(0.5 + score / 6'000.0, 0.01, 0.99);
}

class Search {
public:
    Search(int side, int candidateBudget) : player(side), budget(candidateBudget) {}

    void visit(const Board& board, const std::array<int, 4>& dice, int diceCount,
               int next = 0, Turn turn = {}) {
        if (turn.count + diceCount - next < best.count) return;
        if (next == diceCount || gameOver(board)) {
            consider(board, turn);
            return;
        }

        const int start = board[player][bar] > 0 ? bar : 1;
        bool canMove = false;
        for (int from = start; from <= bar; ++from) {
            const Move move{from, dice[next]};
            if (!legal(board, player, move)) continue;
            canMove = true;
            auto updated = board;
            play(updated, player, move);
            turn.moves[turn.count] = move;
            ++turn.count;
            visit(updated, dice, diceCount, next + 1, turn);
            --turn.count;
        }
        if (!canMove) visit(board, dice, diceCount, next + 1, turn);
    }

    Reply reply() const {
        Reply result{200, std::to_string(estimate(bestScore)), {}};
        for (int step = 0; step < static_cast<int>(best.moves.size()); ++step) {
            const auto move = step < best.count ? best.moves[step] : Move{};
            result.values.push_back(std::to_string(move.from) + "," + std::to_string(move.die));
        }
        return result;
    }

private:
    void consider(const Board& board, const Turn& turn) {
        const auto singleDie = turn.count == 1 ? turn.moves.front().die : 0;
        const auto bestSingleDie = best.count == 1 ? best.moves.front().die : 0;
        if (turn.count < best.count || (turn.count == best.count && singleDie < bestSingleDie)) {
            return;
        }

        // The budget limits ranking within each legality tier. It never truncates
        // the check for a turn that uses more dice or must use the larger die.
        if (turn.count > best.count || singleDie > bestSingleDie) ranked = 0;
        if (ranked >= budget) return;
        const auto score = evaluate(board, player);
        if (ranked == 0 || score > bestScore) {
            best = turn;
            bestScore = score;
        }
        ++ranked;
    }

    int player;
    int budget;
    int ranked = 0;
    int bestScore = 0;
    Turn best;
};

class Kay final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        std::lock_guard<std::mutex> lock(mutex);
        if (arguments.empty()) return {400, {}, {}};
        if (arguments[0] == "init") {
            if (arguments.size() != 1) return {400, {}, {}};
            board = initialBoard();
            player = 0;
            return {204, {}, {}};
        }
        if (arguments[0] == "move") return move(arguments);
        if (arguments[0] == "search") return search(arguments);
        return {204, {}, {}};
    }

private:
    Reply move(const std::vector<std::string>& arguments) {
        if (arguments.size() != 9) return {400, {}, {}};
        if (gameOver(board)) return {200, "False", {}};
        auto updated = board;
        for (std::size_t index = 1; index < arguments.size(); index += 2) {
            const auto from = decimal(arguments[index]);
            const auto die = decimal(arguments[index + 1]);
            if (!from || !die || *from < 0 || *from > bar || *die < 0 || *die > 6) {
                return {400, {}, {}};
            }
            if (*from == 0) continue;
            const Move step{*from, *die};
            if (*die == 0 || !legal(updated, player, step)) return {200, "False", {}};
            play(updated, player, step);
        }
        board = updated;
        player = 1 - player;
        return {200, "True", {}};
    }

    Reply search(const std::vector<std::string>& arguments) const {
        if (arguments.size() != 4) return {400, {}, {}};
        const auto requestedBudget = decimal(arguments[1]);
        const auto first = decimal(arguments[2]);
        const auto second = decimal(arguments[3]);
        if ((!requestedBudget && !arguments[1].empty()) || !first || !second ||
            *first < 1 || *first > 6 || *second < 1 || *second > 6) {
            return {400, {}, {}};
        }
        if (gameOver(board)) return {204, {}, {}};

        const auto limit = requestedBudget.value_or(0);
        Search search(player, limit > 0 ? std::min(limit, maximumSearchBudget) : defaultSearchBudget);
        if (*first == *second) {
            search.visit(board, {*first, *first, *first, *first}, 4);
        } else {
            search.visit(board, {*first, *second, 0, 0}, 2);
            search.visit(board, {*second, *first, 0, 0}, 2);
        }
        return search.reply();
    }

    Board board = initialBoard();
    int player = 0;
    std::mutex mutex;
};

} // namespace

std::unique_ptr<Module> openKay(const std::filesystem::path&) {
    return std::make_unique<Kay>();
}

} // namespace ourin::kagari::saori
