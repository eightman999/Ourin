#include "../module.hpp"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <future>
#include <iostream>
#include <random>
#include <sstream>
#include <utility>

// This symbol comes from the unmodified pinned author source in the test build.
std::string __request(std::string request);

namespace {
using ourin::kagari::saori::openTexasHoldem;
using ourin::kagari::saori::Reply;
using Arguments = std::vector<std::string>;

Reply authorReply(const Arguments& arguments) {
    std::string wire = "EXECUTE SAORI/1.0\r\nCharset: UTF-8\r\n";
    for (size_t i = 0; i < arguments.size(); ++i) {
        wire += "Argument" + std::to_string(i) + ": " + arguments[i] + "\r\n";
    }
    std::istringstream response(__request(wire + "\r\n"));
    std::string protocol;
    Reply reply;
    response >> protocol >> reply.status;
    assert(protocol == "SAORI/1.0");
    for (std::string line; std::getline(response, line);) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.rfind("Result: ", 0) == 0) {
            reply.result = line.substr(8);
        } else if (line.rfind("Value", 0) == 0) {
            const auto separator = line.find(": ");
            assert(separator != std::string::npos);
            const auto index = std::stoul(line.substr(5, separator - 5));
            if (reply.values.size() <= index) reply.values.resize(index + 1);
            reply.values[index] = line.substr(separator + 2);
        }
    }
    return reply;
}

void equal(const Reply& actual, const Reply& expected) {
    assert(actual.status == expected.status);
    assert(actual.result == expected.result);
    assert(actual.values == expected.values);
}

double rate(const Reply& response) {
    assert(response.status == 200 && response.values.empty());
    size_t parsed = 0;
    const auto value = std::stod(response.result, &parsed);
    assert(parsed == response.result.size() && std::isfinite(value) && value >= 0 && value <= 100);
    return value;
}
} // namespace

int main() {
    const auto module = openTexasHoldem({});
    const std::vector<std::pair<Arguments, Reply>> hands{
        {{"hand", "S1", "D2"}, {200, "1", {"14", "2"}}},
        {{"hand", "S1", "H1"}, {200, "2", {"14"}}},
        {{"hand", "S1", "H1", "D13", "C13", "C2"}, {200, "3", {"14", "13", "2"}}},
        {{"hand", "S5", "H5", "D5", "C13", "C2"}, {200, "4", {"5", "13", "2"}}},
        {{"hand", "S4", "H5", "C7", "S6", "D8", "H4", "C12"}, {200, "5", {"9"}}},
        {{"hand", "S1", "S3", "S8", "S11", "S13"}, {200, "6", {"14", "13", "11", "8", "3"}}},
        {{"hand", "S4", "H4", "D4", "S10", "C10"}, {200, "7", {"4", "10"}}},
        {{"hand", "S2", "H2", "D2", "C2", "C1"}, {200, "8", {"2", "14"}}},
        {{"hand", "S2", "S3", "S4", "S5", "S6"}, {200, "9", {"7"}}},
    };
    for (const auto& [input, expected] : hands) {
        equal(authorReply(input), expected);
        equal(module->request(input), expected);
    }

    // Both four-card inputs occur when scoring the shared turn board by itself.
    // The pinned original reaches __builtin_unreachable for these missing kickers.
    equal(module->request({"hand", "S1", "H1", "D13", "C13"}), {200, "3", {"14", "13"}});
    equal(module->request({"hand", "S2", "H2", "D2", "C2"}), {200, "8", {"2"}});

    std::mt19937 random(579237);
    Arguments deck;
    for (char suit : std::string("SHCD")) {
        for (int rank = 1; rank <= 13; ++rank) deck.push_back(suit + std::to_string(rank));
    }
    int compared = 0;
    for (size_t size = 2; size <= 7; ++size) {
        for (int round = 0; round < 100; ++round) {
            std::shuffle(deck.begin(), deck.end(), random);
            Arguments input{"hand"};
            input.insert(input.end(), deck.begin(), deck.begin() + size);
            const auto actual = module->request(input);
            if (size != 4 || (actual.result != "3" && actual.result != "8")) {
                equal(actual, authorReply(input));
                ++compared;
            }
            std::shuffle(input.begin() + 1, input.end(), random);
            equal(module->request(input), actual);
        }
    }
    assert(compared >= 590);

    const Arguments win{"estimate", "5", "D2", "C5", "H8", "S11", "D12", "2", "S1", "H1", "S7", "H7"};
    const Arguments lose{"estimate", "5", "D2", "C5", "H8", "S11", "D12", "2", "S7", "H7", "S1", "H1"};
    const Arguments tie{"estimate", "5", "D2", "C5", "H8", "S11", "D12", "2", "S1", "H1", "C1", "D1"};
    for (const auto& [args, expected] : std::vector<std::pair<Arguments, double>>{{win, 100}, {lose, 0}, {tie, 100}}) {
        const auto actual = module->request(args);
        equal(actual, authorReply(args));
        assert(rate(actual) == expected);
    }

    for (const auto& args : std::vector<Arguments>{
             {"estimate", "3", "D7", "C11", "S4", "3", "H1", "D1"},
             {"estimate", "3", "D7", "C11", "S4", "3", "H1", "D1", "S4", "C4"},
             {"estimate", "0", "3", "S9", "H9", "D2", "N0", "C13", "N0"},
             {"estimate", "0", "2", "S9", "H9", "D2"},
             {"estimate", "0", "10", "S9", "H9"},
         }) {
        // The fixed source takes 1,000 independent Monte Carlo samples.
        assert(std::abs(rate(module->request(args)) - rate(authorReply(args))) <= 12.0);
    }

    equal(module->request({}), {400, {}, {}});
    equal(module->request({"estimate"}), {400, {}, {}});
    for (const auto& args : std::vector<Arguments>{
             {"unknown"}, {"hand", "S1"}, {"hand", "S-1", "D2"}, {"hand", "S16", "D2"},
             {"hand", "", "D2"}, {"hand", "S2junk", "D2"}, {"hand", "Q2", "D2"},
             {"estimate", "-1", "2"}, {"estimate", "6", "2"}, {"estimate", "0", "0"},
             {"estimate", "0", "11"}, {"estimate", "1", "S1"}, {"estimate", "0", "2", "D24"},
         }) {
        equal(module->request(args), {200, "-1", {}});
    }

    auto other = std::async(std::launch::async, [&] { return openTexasHoldem({})->request(lose); });
    assert(rate(module->request(win)) == 100);
    assert(rate(other.get()) == 0);
    std::cout << "TexasHoldemUtil: " << compared << " author comparisons, 600 permutations, fixed and sampled estimates passed\n";
}
