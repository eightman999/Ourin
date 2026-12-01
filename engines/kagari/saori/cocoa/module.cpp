#include "../module.hpp"

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <mutex>
#include <optional>

namespace ourin::kagari::saori {
namespace {

using Squares = std::uint64_t;
constexpr int width = 8;
constexpr int squareCount = width * width;

constexpr Squares squareAt(int x, int y) { return Squares{1} << (y * width + x); }

struct Position {
    Squares player;
    Squares opponent;

    Squares occupied() const { return player | opponent; }
    Position passed() const { return {opponent, player}; }
};

constexpr Position initial{squareAt(4, 3) | squareAt(3, 4), squareAt(3, 3) | squareAt(4, 4)};
constexpr Squares corners = squareAt(0, 0) | squareAt(7, 0) | squareAt(0, 7) | squareAt(7, 7);
constexpr Squares edges = 0xff818181818181ffULL & ~corners;

// Bit y*8+x matches the reported board order. Mask the source columns before
// shifting so the left and right edges cannot wrap into an adjacent row.
constexpr Squares notLeft = 0xfefefefefefefefeULL;
constexpr Squares notRight = 0x7f7f7f7f7f7f7f7fULL;
struct Direction {
    int distance;
    Squares source;
};
constexpr std::array<Direction, 8> directions{{
    {-9, notLeft}, {-8, ~Squares{0}}, {-7, notRight}, {-1, notLeft},
    {1, notRight}, {7, notLeft}, {8, ~Squares{0}}, {9, notRight},
}};

Squares shift(Squares squares, Direction direction) {
    const auto source = squares & direction.source;
    return direction.distance < 0 ? source >> -direction.distance : source << direction.distance;
}

Squares legalMoves(Position position) {
    Squares moves = 0;
    for (const auto direction : directions) {
        auto run = shift(position.player, direction) & position.opponent;
        // A bracket has at most six opposing stones. The first is already in run.
        for (int length = 1; length < 6; ++length) {
            run |= shift(run, direction) & position.opponent;
        }
        moves |= shift(run, direction);
    }
    return moves & ~position.occupied();
}

Position played(Position position, Squares move) {
    Squares flipped = 0;
    for (const auto direction : directions) {
        Squares run = 0;
        auto next = shift(move, direction);
        while (next & position.opponent) {
            run |= next;
            next = shift(next, direction);
        }
        if (next & position.player) flipped |= run;
    }
    return {position.opponent & ~flipped, position.player | move | flipped};
}

Squares firstSquare(Squares moves) { return moves & (Squares{0} - moves); }
int count(Squares squares) { return __builtin_popcountll(squares); }

std::string coordinate(Squares square) {
    const auto index = __builtin_ctzll(square);
    return std::to_string(index % width) + "," + std::to_string(index / width);
}

std::optional<int> integer(std::string_view text) {
    int value;
    const auto end = text.data() + text.size();
    const auto parsed = std::from_chars(text.data(), end, value);
    if (parsed.ec != std::errc{} || parsed.ptr != end) return std::nullopt;
    return value;
}

struct SearchResult {
    Squares move;
    int score;
};

class Search {
public:
    SearchResult choose(Position position, Squares moves, int depth) {
        SearchResult best{firstSquare(moves), 0};
        for (int horizon = 1; horizon <= depth; ++horizon) {
            const auto result = solve(position, horizon, -infinity, infinity, best.move);
            if (!result) break;
            best = *result;
        }
        return best;
    }

private:
    // The ghost accepts levels above the recommended 1–9. Return the best
    // completed iteration if a deep search exhausts the deterministic budget.
    static constexpr int infinity = 8192;
    int nodesRemaining_ = 600000;

    static int terminal(Position position) {
        const int margin = count(position.player) - count(position.opponent);
        if (margin == 0) return 0;
        return margin + (margin > 0 ? 4096 : -4096);
    }

    static int evaluate(Position position, Squares moves, Squares opponentMoves) {
        const int cornerBalance = count(position.player & corners) - count(position.opponent & corners);
        const int edgeBalance = count(position.player & edges) - count(position.opponent & edges);
        const int mobility = count(moves) - count(opponentMoves);
        const int margin = count(position.player) - count(position.opponent);
        const auto stoneWeight = count(~position.occupied()) < 16 ? 4 : 1;
        return 90 * cornerBalance + 3 * edgeBalance + 9 * mobility + stoneWeight * margin;
    }

    std::optional<SearchResult> solve(Position position, int depth, int alpha, int beta, Squares preferred = 0) {
        if (nodesRemaining_ == 0) return std::nullopt;
        --nodesRemaining_;
        auto moves = legalMoves(position);
        if (moves == 0 || depth == 0) {
            const auto opponent = position.passed();
            const auto opponentMoves = legalMoves(opponent);
            if ((moves | opponentMoves) == 0) return SearchResult{0, terminal(position)};
            if (depth == 0) return SearchResult{0, evaluate(position, moves, opponentMoves)};
            // A forced pass does not occupy a square or consume search depth.
            const auto result = solve(opponent, depth, -beta, -alpha);
            if (!result) return std::nullopt;
            return SearchResult{0, -result->score};
        }

        SearchResult best{0, -infinity};
        while (moves) {
            auto candidates = moves & preferred;
            if (candidates == 0) candidates = moves & corners;
            if (candidates == 0) candidates = moves;
            const auto move = firstSquare(candidates);
            moves &= ~move;
            const auto next = solve(played(position, move), depth - 1, -beta, -alpha);
            if (!next) return std::nullopt;
            const int score = -next->score;
            if (score > best.score) best = {move, score};
            if (score >= beta) break;
            alpha = std::max(alpha, score);
        }
        return best;
    }
};

class CocoaModule final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        std::lock_guard lock(mutex_);
        if (arguments.empty()) return {204, {}, {}};
        const auto& command = arguments.front();
        if (command == "put") return put(arguments);
        if (command == "move") return move(arguments);
        if (arguments.size() != 1) return {400, {}, {}};
        if (command == "init") {
            position_ = initial;
            blackTurn_ = true;
            return {};
        }
        if (command == "board") return board();
        if (command == "teban") return {200, blackTurn_ ? "Black" : "White", {}};
        if (command == "genMoves") return generate();
        if (command == "pass") {
            if (!mustPass()) return {400, {}, {}};
            position_ = position_.passed();
            blackTurn_ = !blackTurn_;
            return {};
        }
        if (command == "isPass") return {200, mustPass() ? "True" : "False", {}};
        if (command == "isGameOver") return gameOver();
        return {400, {}, {}};
    }

private:
    std::mutex mutex_;
    Position position_ = initial;
    bool blackTurn_ = true;

    Position blackPerspective() const { return blackTurn_ ? position_ : position_.passed(); }

    Reply board() const {
        const auto [black, white] = blackPerspective();
        std::string result;
        result.reserve(squareCount * 2 - 1);
        for (int index = 0; index < squareCount; ++index) {
            const auto square = Squares{1} << index;
            if (index > 0) result += ',';
            result += (black & square) ? '1' : (white & square) ? '2' : '0';
        }
        return {200, std::move(result), {}};
    }

    Reply generate() const {
        auto moves = legalMoves(position_);
        Reply reply{200, std::to_string(count(moves)), {}};
        while (moves) {
            const auto square = firstSquare(moves);
            reply.values.push_back(coordinate(square));
            moves &= ~square;
        }
        return reply;
    }

    Reply put(const std::vector<std::string>& arguments) {
        if (arguments.size() != 3) return {400, {}, {}};
        const auto x = integer(arguments[1]);
        const auto y = integer(arguments[2]);
        if (!x || !y || *x < 0 || *x >= width || *y < 0 || *y >= width) return {400, {}, {}};
        const auto move = squareAt(*x, *y);
        if ((move & legalMoves(position_)) == 0) return {400, {}, {}};
        position_ = played(position_, move);
        blackTurn_ = !blackTurn_;
        return {};
    }

    bool mustPass() const {
        return legalMoves(position_) == 0 && legalMoves(position_.passed()) != 0;
    }

    Reply gameOver() const {
        if (legalMoves(position_) != 0 || legalMoves(position_.passed()) != 0) {
            return {200, "False", {}};
        }
        const auto [black, white] = blackPerspective();
        return {200, "True", {std::to_string(count(black)), std::to_string(count(white))}};
    }

    Reply move(const std::vector<std::string>& arguments) const {
        if (arguments.size() != 2) return {400, {}, {}};
        // The Lua menu accepts positive numeric input and passes tostring of
        // that number, including fractional or scientific notation.
        const auto& text = arguments[1];
        char* end = nullptr;
        const double level = std::strtod(text.c_str(), &end);
        if (end != text.c_str() + text.size() || !std::isfinite(level) || level < 1) return {400, {}, {}};
        const auto moves = legalMoves(position_);
        if (moves == 0) return {204, {}, {}};
        const auto depth = static_cast<int>(std::min(level, static_cast<double>(count(~position_.occupied()))));
        const auto found = Search().choose(position_, moves, depth);
        auto square = coordinate(found.move);
        return {200, square, {square, std::to_string(found.score)}};
    }
};

} // namespace

std::unique_ptr<Module> openCocoa(const std::filesystem::path&) {
    return std::make_unique<CocoaModule>();
}

} // namespace ourin::kagari::saori
