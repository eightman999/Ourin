// SPDX-License-Identifier: Apache-2.0
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <charconv>
#include <cstdlib>

#include <mutex>
#include <optional>
#include <utility>


namespace ourin::kagari::saori {
namespace {

constexpr int boardWidth = 15;
constexpr int cellCount = boardWidth * boardWidth;
constexpr int winningLength = 5;
constexpr int winningScore = 1'000'000;
constexpr int defaultSearchBudget = 10'000;
constexpr int maximumSearchBudget = 100'000;

enum class Stone { Empty, Black, White };

struct Point {
    int x;
    int y;

    Point operator+(Point displacement) const { return {x + displacement.x, y + displacement.y}; }
};

constexpr std::array<Point, 4> directions = {{{1, 0}, {0, 1}, {1, 1}, {-1, 1}}};
using Board = std::array<Stone, cellCount>;

bool contains(Point point) {
    return point.x >= 0 && point.x < boardWidth && point.y >= 0 && point.y < boardWidth;
}

Point pointAt(int position) {
    return {position % boardWidth, position / boardWidth};
}

int offset(Point point) {
    return point.y * boardWidth + point.x;
}

std::string coordinate(int position) {
    const auto point = pointAt(position);
    return std::to_string(point.x) + "," + std::to_string(point.y);
}

Stone opponent(Stone stone) {
    return stone == Stone::Black ? Stone::White : Stone::Black;
}

std::optional<int> decimal(std::string_view text) {
    int value = 0;
    const auto end = text.data() + text.size();
    const auto parsed = std::from_chars(text.data(), end, value);
    if (parsed.ec != std::errc{} || parsed.ptr != end) return std::nullopt;
    return value;
}

struct Run {
    int stones;
    bool open;
};

Run scan(const Board& board, Point origin, Point direction, Stone stone) {
    int stones = 0;
    auto point = origin + direction;
    while (contains(point) && board[offset(point)] == stone) {
        ++stones;
        point = point + direction;
    }
    return {stones, contains(point) && board[offset(point)] == Stone::Empty};
}

bool hasFive(const Board& board, Point origin, Stone stone) {
    return std::any_of(directions.begin(), directions.end(), [&](Point direction) {
        return scan(board, origin, direction, stone).stones + 1 >= winningLength;
    });
}

int placementScore(const Board& board, Point origin, Stone stone) {
    constexpr std::array<int, winningLength> closedWeights = {{0, 0, 2, 16, 180}};
    constexpr std::array<int, winningLength> openWeights = {{0, 2, 15, 160, 3'200}};
    int score = 0;
    for (const auto direction : directions) {
        const auto forward = scan(board, origin, direction, stone);
        const auto backward = scan(board, origin, {-direction.x, -direction.y}, stone);
        const auto length = forward.stones + backward.stones + 1;
        if (length >= winningLength) return winningScore;
        if (forward.open && backward.open) score += openWeights[length];
        else if (forward.open || backward.open) score += closedWeights[length];
    }
    return score;
}

struct Candidate {
    int position;
    int priority;
};

std::vector<Candidate> candidates(const Board& board, Stone turn) {
    std::vector<Candidate> result;
    for (int position = 0; position < cellCount; ++position) {
        if (board[position] != Stone::Empty) continue;
        const auto point = pointAt(position);
        const auto attack = placementScore(board, point, turn);
        const auto defense = placementScore(board, point, opponent(turn));
        const auto middle = boardWidth / 2;
        const auto centerPreference = boardWidth - std::abs(point.x - middle) - std::abs(point.y - middle);
        result.push_back({position, attack * 2 + defense + centerPreference});
    }
    std::stable_sort(result.begin(), result.end(), [](const Candidate& a, const Candidate& b) {
        return a.priority > b.priority;
    });
    return result;
}

Candidate chooseMove(Board board, Stone turn, int budget, const std::vector<Candidate>& ranked) {
    auto best = ranked.front();
    if (best.priority >= winningScore * 2 || ranked.size() == 1) return best;

    // A full reply scan gives every explored move the same opponent budget.
    // Move ordering supplies a legal result even when the budget is too small for a reply scan.
    const auto replyCount = static_cast<int>(ranked.size()) - 1;
    const auto explored = std::min(static_cast<int>(ranked.size()), budget / replyCount);
    if (explored == 0) return best;

    best.priority = -3 * winningScore;
    for (int index = 0; index < explored; ++index) {
        const auto candidate = ranked[index];
        board[candidate.position] = turn;
        int strongestReply = 0;
        for (const auto reply : ranked) {
            if (reply.position == candidate.position) continue;
            const auto rank = placementScore(board, pointAt(reply.position), opponent(turn));
            strongestReply = std::max(strongestReply, rank);
            if (strongestReply == winningScore) break;
        }
        board[candidate.position] = Stone::Empty;
        const auto score = candidate.priority - strongestReply * 2;
        if (score > best.priority) best = {candidate.position, score};
    }
    return best;
}

class Sharo final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        std::lock_guard lock(mutex_);
        if (arguments.empty()) return {204, {}, {}};
        const auto& command = arguments.front();
        if (command == "init") {
            board_.fill(Stone::Empty);
            turn_ = Stone::Black;
            return {204, {}, {}};
        }
        if (command == "board") return serializedBoard();
        if (command == "teban") return {200, turn_ == Stone::Black ? "Black" : "White", {}};
        if (command == "put") return put(arguments);
        if (command == "genHits") return legalCoordinates();
        if (command == "isGameOver") {
            const auto winner = outcome();
            if (winner.empty()) return {200, "False", {}};
            return {200, "True", {std::string(winner)}};
        }
        if (command == "search") return search(arguments);
        return {204, {}, {}};
    }

private:
    std::mutex mutex_;
    Board board_{};
    Stone turn_ = Stone::Black;

    Reply serializedBoard() const {
        std::string result;
        result.reserve(board_.size() * 2);
        for (const auto stone : board_) {
            result += static_cast<char>('0' + static_cast<int>(stone));
            result += ',';
        }
        return {200, std::move(result), {}};
    }

    Reply put(const std::vector<std::string>& arguments) {
        if (arguments.size() < 3) return {400, {}, {}};
        const auto x = decimal(arguments[1]);
        const auto y = decimal(arguments[2]);
        if (!x || !y) return {400, {}, {}};
        const Point point{*x, *y};
        const bool placed = contains(point) && board_[offset(point)] == Stone::Empty;
        if (placed) board_[offset(point)] = turn_;
        // The numeric invalid-move result advances the turn without placing a stone.
        turn_ = opponent(turn_);
        return {200, placed ? "True" : "False", {}};
    }

    Reply legalCoordinates() const {
        std::vector<std::string> moves;
        for (int position = 0; position < cellCount; ++position) {
            if (board_[position] == Stone::Empty) moves.push_back(coordinate(position));
        }
        return {200, std::to_string(moves.size()), std::move(moves)};
    }

    std::string_view outcome() const {
        bool hasEmpty = false;
        bool whiteWins = false;
        for (int position = 0; position < cellCount; ++position) {
            const auto stone = board_[position];
            if (stone == Stone::Empty) {
                hasEmpty = true;
                continue;
            }
            if (stone == Stone::White && whiteWins) continue;
            if (!hasFive(board_, pointAt(position), stone)) continue;
            if (stone == Stone::Black) return "Black";
            whiteWins = true;
        }
        if (whiteWins) return "White";
        return hasEmpty ? "" : "Draw";
    }

    Reply search(const std::vector<std::string>& arguments) const {
        const auto requested = arguments.size() > 1 ? decimal(arguments[1]) : std::optional(defaultSearchBudget);
        if (!requested || *requested < 0) return {400, {}, {}};
        if (!outcome().empty()) return {204, {}, {}};
        const auto ranked = candidates(board_, turn_);
        const auto move = chooseMove(board_, turn_, std::min(*requested, maximumSearchBudget), ranked);
        const auto cell = coordinate(move.position);
        return {200, cell, {cell, std::to_string(move.priority)}};
    }
};

} // namespace

std::unique_ptr<Module> openSharo(const std::filesystem::path&) {
    return std::make_unique<Sharo>();
}

} // namespace ourin::kagari::saori
