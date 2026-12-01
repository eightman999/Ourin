# Sharo SAORI for KAGARI

「盤上の隅っこで」1.0.0 の gomoku が使う `saori/sharo/sharo.dll` の入出力を独立実装しています。公式NARに同梱されるTatakinovのSharoはMITライセンスです。固定NARのSHA-256は `7f619f3267b8a92172234822f5d405fce1fd2d96c276828e8497165c6c9c03a4`、Windows DLLは `f30d0f55c1448689cd4e862e489fda1a826dd528c3c1f33fc291edbafcd2a326` です。 [公式NAR](https://github.com/Tatakinov/banjou_no_sumikko_de/releases/download/1.0.0/banjou_no_sumikko_de.nar) [対局のLua](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/talk/game/gomoku/game.lua)

盤は15×15で、黒が先手です。黒白それぞれの原版勝利判定を静的に展開し、盤内の縦・横・斜めに並ぶ572個の5セル窓と一致することを確認しました。5個以上の同色連続は勝ちです。三三と四四にも着手できます。満盤で勝者がいなければ引き分けです。

`init` は盤を消去して黒番に戻し、204を返します。`board` の `Result` は行優先で225個の数値をカンマ区切りで返し、末尾にもカンマが付きます。`genHits` は空マスを行優先で列挙します。着手座標は左上を `0,0` とし、既に埋まっている座標や盤外の数値座標への `put` は `False` を返して手番を進めます。 `isGameOver` が真のときは `Value0` が `Black`、`White`、`Draw` のいずれかになります。 [盤の表示を作るLua](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/talk/game/gomoku/view.lua)

`search` は盤と手番を保持したまま、`Result` と `Value0` に座標、`Value1` に評価値を返します。1手先の勝ちと、相手の次の応手を評価します。既定の探索予算は10,000、上限は100,000です。CPUの着手と評価値にはこの実装独自の探索を使います。

```sh
sharo_test_dir="$(mktemp -d)"
clang++ -std=c++17 -O2 -Wall -Wextra -Werror \
  engines/kagari/saori/sharo/module.cpp engines/kagari/saori/sharo/test_sharo.cpp \
  -o "$sharo_test_dir/test_sharo"
"$sharo_test_dir/test_sharo"
```
