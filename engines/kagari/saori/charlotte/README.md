# Charlotte SAORI for KAGARI

「盤上の隅っこで」1.0.0 のコリドールが使う Charlotte SAORI の独立実装です。公式NARの SHA-256 は `7f619f3267b8a92172234822f5d405fce1fd2d96c276828e8497165c6c9c03a4`、元の Windows DLL は `9a81663c776119204162a167cc054d5a288dd2ab382a858086f323a2efe79cc9` です。同梱のMITライセンス原文を `LICENSE.Charlotte.txt` に記録しています。 [公式NAR](https://github.com/Tatakinov/banjou_no_sumikko_de/releases/download/1.0.0/banjou_no_sumikko_de.nar) [対局のLua](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/talk/game/quoridor/game.lua)

盤は9×9の行優先で、駒は0～8、壁の基点は0～7の座標を使います。人数2・3・4人で、持ち壁は順に10・6・5枚です。置かれた壁と置ける壁は行優先、着手先は左・右・上・下の順です。着手または設置が成功したときに手番を進めます。壁の重なり・交差を拒否し、全員がいずれかのゴールマスへ到達できる場合に壁を設置します。駒は隣の駒を飛び越えられ、直進できないときには斜めの着手を選べます。 [Gigamic公式ルール](https://export.gigamic.com/wp-content/uploads/2021/01/INS-RULES-QUORIDOR_10-2016.pdf#page=2)

元 DLL の終局判定は、3・4人戦のP3下辺と4人戦のP4左辺をどちらも駒ID `2` と比較します。4人戦の初期局面ではP2が `(0,4)` におり、元 DLL の判定は即座にP4勝利になります（PE32の `isGameOver` が呼ぶ勝敗判定 `0x100058f0`）。本実装では、全員が自分の駒で開始辺の反対側に到達したときに勝ちます。

`search` は盤を保持したまま合法な移動または壁を返します。各ゴールまでの距離と、次の相手が一手で勝てるかを評価する独自のCPUです。

```sh
charlotte_test_dir="$(mktemp -d)"
clang++ -std=c++17 -O2 -Wall -Wextra -Werror \
  engines/kagari/saori/charlotte/module.cpp engines/kagari/saori/charlotte/test_charlotte.cpp \
  -o "$charlotte_test_dir/test_charlotte"
"$charlotte_test_dir/test_charlotte"
```

独立した隣接グラフで合法手、経路を完全に塞ぐ壁、壁の個数、CPUの移動・壁と9通りの勝者を照合します。
