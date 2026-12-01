#include "../module.hpp"

#include <algorithm>
#include <array>
#include <ctime>
#include <iostream>
#include <random>
#include <set>
#include <stdexcept>

using ourin::kagari::saori::Module;
using ourin::kagari::saori::Reply;
using ourin::kagari::saori::openMahjongUtil;

namespace {

void require(bool success, const char* description) {
    if (!success) throw std::runtime_error(description);
}

Reply shanten(Module& module, const std::string& hand) {
    return module.request({"shanten_normal", hand});
}

void golden(Module& module, const std::string& hand, const std::string& score,
            const std::vector<std::string>& values) {
    const auto reply = shanten(module, hand);
    require(reply.status == 200 && reply.result == score && reply.values == values, "golden response differs");
}

void basics(Module& module) {
    // Author README's shanten_normal example excludes seven pairs and orphans.
    golden(module, "1m9m1p9p1s9s1z2z3z4z5z6z7z7z", "7",
           {"7z7z,1m,9m,1p,9p,1s,9s,1z,2z,3z,4z,5z,6z"});
    golden(module, "2p2p3p3p4p4p5p5p6p6p7p7p8p8p", "-1",
           {"2p2p,3p4p5p,3p4p5p,6p7p8p,6p7p8p",
            "5p5p,2p3p4p,2p3p4p,6p7p8p,6p7p8p",
            "8p8p,2p3p4p,2p3p4p,5p6p7p,5p6p7p"});
    golden(module, "4p4p<1m2m3m><4m4m4m><5s5s5s5s>(1z1z1z1z)", "-1",
           {"4p4p,<1m2m3m>,<4m4m4m>,<5s5s5s5s>,(1z1z1z1z)"});
    golden(module, "3z8m(1m1m1m1m)", "8", {",8m,3z,(1m1m1m1m)"});
    golden(module, "8m", "12", {",8m"});
    golden(module, "1m2m3m1p2p3p1s2s3s1z1z1z2z2z3z", "-1",
           {"2z2z,1m2m3m,1p2p3p,1s2s3s,1z1z1z,3z"});
    const auto thirteen = shanten(module, "1m2m3m5p6p7p8p9p9p2s3s4s4s");
    require(thirteen.status == 200 && thirteen.result == "1" && thirteen.values.size() == 12 &&
            thirteen.values.front() == "9p9p,1m2m3m,5p7p,6p8p,2s3s4s,4s" &&
            thirteen.values.back() == ",1m2m3m,5p6p7p,8p9p,9p,2s3s4s,4s", "13-tile order changed");
    const auto sequenced = shanten(module, "1m3m3m5m6m8m2s3s1z2z2z<3m4m5m>");
    require(sequenced.status == 200 && sequenced.result == "2" && sequenced.values.size() == 5 &&
            sequenced.values.front() == "3m3m,6m8m,1m,2s3s,2z2z,1z,<3m4m5m>", "open sequence differs");
}

void invalid(Module& module) {
    for (const auto hand : {"", "12m", "0p", "8z", "1M", "1mm", "1m2", "1m 1p", "<1s1s1s>",
                            "1m(1z1z1z)", "1m<3m2m1m>", "1m<1m1m2m>", "1m<1m2p3s>",
                            "1m<1z2z3z>", "1m<1z1z1z1z)", "1m<1z1z1z", "1m<1z1z1z>9p",
                            "1m<1z1z1z>(1z1z1z1z)", "1m1m1m1m1m", "1m<1m1m1m1m>",
                            "1m<1z1z1z><2z2z2z><3z3z3z><4z4z4z><5z5z5z>"}) {
        const auto reply = shanten(module, hand);
        require(reply.status == 400 && reply.result.empty() && reply.values.empty(), "malformed hand was accepted");
    }
    require(module.request({"shanten", "1m"}).status == 400, "unsupported command was accepted");
    require(module.request({"shanten_normal"}).status == 400, "missing hand was accepted");
    golden(module, "8m", "12", {",8m"});
}

std::vector<std::string> tileTypes() {
    std::vector<std::string> all;
    for (const char suit : std::string_view("mpsz")) {
        for (char rank = '1'; rank <= (suit == 'z' ? '7' : '9'); ++rank) all.push_back(std::string{rank, suit});
    }
    return all;
}

std::string concatenate(const std::vector<std::string>& tiles) {
    std::string hand;
    for (const auto& tile : tiles) hand += tile;
    return hand;
}

void inputOrder(Module& module) {
    std::vector<std::string> deck;
    const auto types = tileTypes();
    for (int copy = 0; copy < 4; ++copy) deck.insert(deck.end(), types.begin(), types.end());
    std::mt19937 random(20261202);
    for (int trial = 0; trial < 500; ++trial) {
        std::shuffle(deck.begin(), deck.end(), random);
        std::vector<std::string> hand(deck.begin(), deck.begin() + 13 + trial % 3);
        const auto randomOrder = shanten(module, concatenate(hand));
        std::sort(hand.begin(), hand.end());
        const auto sortedOrder = shanten(module, concatenate(hand));
        require(randomOrder.status == 200 && randomOrder.result == sortedOrder.result &&
                !randomOrder.values.empty() && randomOrder.values == sortedOrder.values, "closed tile order leaked");
    }
}

void candidateBatch(Module& module) {
    const std::vector<std::string> flush{"1m", "1m", "2m", "2m", "3m", "3m", "4m", "4m", "5m", "5m",
                                         "6m", "6m", "7m", "8m"};
    std::set<std::string> batch;
    const auto types = tileTypes();
    for (std::size_t remove = 0; remove < flush.size(); ++remove) {
        auto discarded = flush;
        discarded.erase(discarded.begin() + remove);
        batch.insert(concatenate(discarded));
        for (const auto& draw : types) {
            if (draw == flush[remove] || std::count(discarded.begin(), discarded.end(), draw) == 4) continue;
            auto candidate = discarded;
            candidate.push_back(draw);
            std::sort(candidate.begin(), candidate.end());
            batch.insert(concatenate(candidate));
        }
    }

    const auto start = std::clock();
    for (const auto& hand : batch) {
        const auto reply = shanten(module, hand);
        require(reply.status == 200 && !reply.values.empty(), "candidate batch returned an incomplete result");
    }
    const auto elapsed = 1000.0 * static_cast<double>(std::clock() - start) / CLOCKS_PER_SEC;
    std::cout << batch.size() << " dense discard/draw candidates in " << elapsed << " CPU ms\n";
}

void analysisBudget(Module& module) {
    const std::string all = concatenate(tileTypes());
    const auto reply = shanten(module, all + all + all + all);
    require(reply.status == 503, "large combinatorial workload did not exercise the capacity limit");
    golden(module, "8m", "12", {",8m"});
}

} // namespace

int main() {
    const auto module = openMahjongUtil({});
    basics(*module);
    invalid(*module);
    inputOrder(*module);
    candidateBatch(*module);
    analysisBudget(*module);
}
