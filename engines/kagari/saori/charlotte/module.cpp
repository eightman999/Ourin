// SPDX-License-Identifier: Apache-2.0
#include "../module.hpp"

#include <algorithm>
#include <array>
#include <charconv>
#include <mutex>
#include <optional>
#include <utility>

namespace ourin::kagari::saori {
namespace {

constexpr int boardWidth = 9;
constexpr int cells = boardWidth * boardWidth;
constexpr int wallWidth = boardWidth - 1;
constexpr int wallCells = wallWidth * wallWidth;
constexpr int maximumPlayers = 4;
constexpr int defaultPlayers = 2;

struct Point {
    int x;
    int y;

    Point operator+(Point step) const { return {x + step.x, y + step.y}; }
    bool operator==(Point other) const { return x == other.x && y == other.y; }
};

constexpr std::array<Point, 4> directions = {{{-1, 0}, {1, 0}, {0, -1}, {0, 1}}};

enum class Edge { Top, Right, Bottom, Left };
enum class Orientation { Horizontal, Vertical };

struct Wall {
    Point anchor;
    Orientation orientation;
};

bool inside(Point point, int size) {
    return point.x >= 0 && point.x < size && point.y >= 0 && point.y < size;
}

int index(Point point, int size) {
    return point.y * size + point.x;
}

std::string coordinate(Point point) {
    return std::to_string(point.x) + "," + std::to_string(point.y);
}

std::string playerName(int player) {
    return "Player" + std::to_string(player + 1);
}

std::optional<int> integer(std::string_view text) {
    int value = 0;
    const auto end = text.data() + text.size();
    const auto parsed = std::from_chars(text.data(), end, value);
    if (parsed.ec != std::errc{} || parsed.ptr != end) return std::nullopt;
    return value;
}

std::optional<Point> pointArgument(const std::vector<std::string>& arguments) {
    if (arguments.size() < 3) return std::nullopt;
    const auto x = integer(arguments[1]);
    const auto y = integer(arguments[2]);
    if (!x || !y) return std::nullopt;
    return Point{*x, *y};
}

bool reaches(Point point, Edge edge) {
    switch (edge) {
    case Edge::Top: return point.y == 0;
    case Edge::Right: return point.x == boardWidth - 1;
    case Edge::Bottom: return point.y == boardWidth - 1;
    case Edge::Left: return point.x == 0;
    }
    return false;
}

struct Pawn {
    Point square;
    Edge goal;
    int walls;
};

using WallGrid = std::array<bool, wallCells>;

struct State {
    explicit State(int playerCount = defaultPlayers) : count(playerCount) {
        constexpr std::array<int, maximumPlayers + 1> allotment = {{0, 0, 10, 6, 5}};
        const auto walls = allotment[count];
        pawns = {{{{4, 8}, Edge::Top, walls},
                  {{0, 4}, Edge::Right, walls},
                  {{4, 0}, Edge::Bottom, walls},
                  {{8, 4}, Edge::Left, walls}}};
        if (count == 2) pawns[1] = pawns[2];
    }

    int count;
    int turn = 0;
    std::array<Pawn, maximumPlayers> pawns;
    WallGrid horizontal{};
    WallGrid vertical{};

    int occupant(Point square) const {
        for (int player = 0; player < count; ++player) {
            if (pawns[player].square == square) return player + 1;
        }
        return 0;
    }

    std::optional<int> winner() const {
        for (int player = 0; player < count; ++player) {
            if (reaches(pawns[player].square, pawns[player].goal)) return player;
        }
        return std::nullopt;
    }

    void advance() { turn = (turn + 1) % count; }

    bool hasWall(Orientation orientation, Point anchor) const {
        if (!inside(anchor, wallWidth)) return false;
        const auto& grid = orientation == Orientation::Horizontal ? horizontal : vertical;
        return grid[index(anchor, wallWidth)];
    }

    void addWall(Wall wall) {
        auto& grid = wall.orientation == Orientation::Horizontal ? horizontal : vertical;
        grid[index(wall.anchor, wallWidth)] = true;
    }

    bool stepOpen(Point from, Point to) const {
        if (!inside(to, boardWidth)) return false;
        if (from.x == to.x) {
            const auto y = std::min(from.y, to.y);
            return !hasWall(Orientation::Horizontal, {from.x - 1, y}) &&
                   !hasWall(Orientation::Horizontal, {from.x, y});
        }
        const auto x = std::min(from.x, to.x);
        return !hasWall(Orientation::Vertical, {x, from.y - 1}) &&
               !hasWall(Orientation::Vertical, {x, from.y});
    }

    std::vector<Point> moves() const {
        std::vector<Point> result;
        const auto origin = pawns[turn].square;
        for (const auto step : directions) {
            const auto neighbor = origin + step;
            if (!stepOpen(origin, neighbor)) continue;
            if (occupant(neighbor) == 0) {
                result.push_back(neighbor);
                continue;
            }
            const auto straight = neighbor + step;
            if (stepOpen(neighbor, straight) && occupant(straight) == 0) {
                result.push_back(straight);
                continue;
            }
            for (const auto side : directions) {
                if (side.x * step.x + side.y * step.y != 0) continue;
                const auto diagonal = neighbor + side;
                if (stepOpen(neighbor, diagonal) && occupant(diagonal) == 0) result.push_back(diagonal);
            }
        }
        return result;
    }

    bool hasSpace(Wall wall) const {
        const auto anchor = wall.anchor;
        if (!inside(anchor, wallWidth)) return false;
        const auto across = wall.orientation == Orientation::Horizontal ? Orientation::Vertical : Orientation::Horizontal;
        const auto along = wall.orientation == Orientation::Horizontal ? Point{1, 0} : Point{0, 1};
        return !hasWall(across, anchor) &&
               !hasWall(wall.orientation, anchor) &&
               !hasWall(wall.orientation, anchor + along) &&
               !hasWall(wall.orientation, anchor + Point{-along.x, -along.y});
    }

    int distance(Pawn pawn) const {
        std::array<int, cells> distances;
        distances.fill(-1);
        std::array<Point, cells> queue;
        queue[0] = pawn.square;
        distances[index(pawn.square, boardWidth)] = 0;
        int length = 1;
        for (int front = 0; front < length; ++front) {
            const auto square = queue[front];
            const auto current = distances[index(square, boardWidth)];
            if (reaches(square, pawn.goal)) return current;
            for (const auto step : directions) {
                const auto next = square + step;
                if (!stepOpen(square, next)) continue;
                auto& known = distances[index(next, boardWidth)];
                if (known != -1) continue;
                known = current + 1;
                queue[length++] = next;
            }
        }
        return -1;
    }

    std::optional<std::array<int, maximumPlayers>> distancesToGoals() const {
        std::array<int, maximumPlayers> distances{};
        for (int player = 0; player < count; ++player) {
            const auto distanceToGoal = distance(pawns[player]);
            if (distanceToGoal < 0) return std::nullopt;
            distances[player] = distanceToGoal;
        }
        return distances;
    }

    std::optional<State> placeIfLegal(Wall wall) const {
        if (pawns[turn].walls == 0 || !hasSpace(wall)) return std::nullopt;
        auto candidate = *this;
        candidate.addWall(wall);
        if (!candidate.distancesToGoals()) return std::nullopt;
        --candidate.pawns[turn].walls;
        return candidate;
    }
};

Reply listed(std::vector<std::string> values) {
    return {200, std::to_string(values.size()), std::move(values)};
}

struct Action {
    Point square;
    std::optional<Orientation> wall;
};

int actionScore(State state, const std::array<int, maximumPlayers>& distances) {
    int nearestOpponent = cells;
    for (int player = 0; player < state.count; ++player) {
        if (player != state.turn) nearestOpponent = std::min(nearestOpponent, distances[player]);
    }
    auto score = 10 * (nearestOpponent - distances[state.turn]);
    state.advance();
    // Blocking the next player's immediate win takes priority over gradual progress.
    const auto opponentMoves = state.moves();
    if (std::any_of(opponentMoves.begin(), opponentMoves.end(), [&](Point move) {
        return reaches(move, state.pawns[state.turn].goal);
    })) score -= cells * 20;
    return score;
}

std::optional<Action> suggest(const State& state, int level) {
    std::optional<Action> best;
    int score = -cells * 40;
    for (const auto move : state.moves()) {
        if (reaches(move, state.pawns[state.turn].goal)) return Action{move, std::nullopt};
        auto candidate = state;
        candidate.pawns[state.turn].square = move;
        const auto distances = candidate.distancesToGoals();
        if (!distances) continue;
        const auto rank = actionScore(candidate, *distances);
        if (rank > score) {
            best = Action{move, std::nullopt};
            score = rank;
        }
    }
    if (state.pawns[state.turn].walls == 0) return best;
    for (const auto orientation : {Orientation::Horizontal, Orientation::Vertical}) {
        for (int y = 0; y < wallWidth; ++y) {
            for (int x = 0; x < wallWidth; ++x) {
                const Wall wall{{x, y}, orientation};
                if (!state.hasSpace(wall)) continue;
                auto candidate = state;
                candidate.addWall(wall);
                const auto distances = candidate.distancesToGoals();
                if (!distances) continue;
                const auto rank = actionScore(candidate, *distances) - (level >= 2 ? 3 : 12);
                if (rank > score) {
                    best = Action{wall.anchor, wall.orientation};
                    score = rank;
                }
            }
        }
    }
    return best;
}

class Charlotte final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        std::lock_guard lock(mutex_);
        if (arguments.empty()) return {204, {}, {}};
        const auto& command = arguments.front();
        if (command == "init") {
            const auto count = arguments.size() > 1 ? integer(arguments[1]).value_or(defaultPlayers) : defaultPlayers;
            state_ = State(count >= defaultPlayers && count <= maximumPlayers ? count : defaultPlayers);
            return {204, {}, {}};
        }
        if (command == "board") return board();
        if (command == "teban") return {200, playerName(state_.turn), {}};
        if (command == "getPlayerPos") {
            const auto square = state_.pawns[state_.turn].square;
            return {200, {}, {std::to_string(square.x), std::to_string(square.y)}};
        }
        if (command == "genMoves") {
            std::vector<std::string> moves;
            for (const auto square : state_.moves()) moves.push_back(coordinate(square));
            return listed(std::move(moves));
        }
        if (command == "getHBar") return walls(Orientation::Horizontal, false);
        if (command == "getVBar") return walls(Orientation::Vertical, false);
        if (command == "puttableHBar") return walls(Orientation::Horizontal, true);
        if (command == "puttableVBar") return walls(Orientation::Vertical, true);
        if (command == "move") return move(arguments);
        if (command == "put") return put(arguments);
        if (command == "isGameOver") {
            const auto winner = state_.winner();
            return winner ? Reply{200, "True", {playerName(*winner)}} : Reply{200, "False", {}};
        }
        if (command == "search") return search(arguments);
        return {204, {}, {}};
    }

private:
    std::mutex mutex_;
    State state_;

    Reply board() const {
        std::string result;
        result.reserve(cells * 2);
        for (int y = 0; y < boardWidth; ++y) {
            for (int x = 0; x < boardWidth; ++x) {
                result += static_cast<char>('0' + state_.occupant({x, y}));
                result += ',';
            }
        }
        return {200, std::move(result), {}};
    }

    Reply walls(Orientation orientation, bool available) const {
        std::vector<std::string> values;
        for (int y = 0; y < wallWidth; ++y) {
            for (int x = 0; x < wallWidth; ++x) {
                const Point anchor{x, y};
                const auto match = available ? state_.placeIfLegal({anchor, orientation}).has_value()
                                             : state_.hasWall(orientation, anchor);
                if (match) values.push_back(coordinate(anchor));
            }
        }
        return listed(std::move(values));
    }

    Reply move(const std::vector<std::string>& arguments) {
        const auto target = pointArgument(arguments);
        if (!target) return {400, {}, {}};
        const auto legal = state_.moves();
        if (std::find(legal.begin(), legal.end(), *target) == legal.end()) return {200, "False", {}};
        state_.pawns[state_.turn].square = *target;
        state_.advance();
        return {200, "True", {}};
    }

    Reply put(const std::vector<std::string>& arguments) {
        const auto anchor = pointArgument(arguments);
        if (!anchor || arguments.size() < 4 || (arguments[3] != "H" && arguments[3] != "V")) return {400, {}, {}};
        const auto orientation = arguments[3] == "H" ? Orientation::Horizontal : Orientation::Vertical;
        auto candidate = state_.placeIfLegal({*anchor, orientation});
        if (!candidate) return {200, "False", {}};
        state_ = std::move(*candidate);
        state_.advance();
        return {200, "True", {}};
    }

    Reply search(const std::vector<std::string>& arguments) const {
        const auto level = arguments.size() > 1 ? integer(arguments[1]).value_or(1) : 1;
        if (state_.winner()) return {204, {}, {}};
        const auto action = suggest(state_, level);
        if (!action) return {204, {}, {}};
        if (action->wall) {
            return {200, "put", {coordinate(action->square), *action->wall == Orientation::Horizontal ? "H" : "V"}};
        }
        return {200, "move", {coordinate(action->square)}};
    }
};

} // namespace

std::unique_ptr<Module> openCharlotte(const std::filesystem::path&) {
    return std::make_unique<Charlotte>();
}

} // namespace ourin::kagari::saori
