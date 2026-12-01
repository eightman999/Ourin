# MahjongUtil for KAGARI

「盤上の隅っこで」1.0.0 が呼ぶ `MahjongUtilCustom.dll` の `shanten_normal` を、Donの公開版MahjongUtil v1.0.0から移植しました。牌の表記、面子と塔子を選ぶ順序、一般手の評価式を引き継ぎ、同じ牌構成の計算を共有します。著作権表示と全ライセンスは `LICENSE.MahjongUtil.txt`、固定したソースは `UPSTREAM.json` に記録しています。 [公開版のソース](https://github.com/nikolat/MahjongUtil/tree/d65aa33359c3691f34e23d723956e83abb510737) [「盤上の隅っこで」の実Lua](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/talk/mahjong/_ai.lua)

手牌は `1m` から `9s` までの数牌と `1z` から `7z` までの字牌を牌ごとに表記します。後続の副露には、順子・刻子・明槓の `<…>` と暗槓の `(…)` を4組まで指定できます。同じ牌は副露も含めて4枚までです。 `Result` にシャンテン数を返し、`Value0` 以降に分解を返します。計算量が上限に達した手は503、分解は最大256件です。配布版Custom DLLの内部実装や出力とは未照合です。 [作者の仕様](https://github.com/nikolat/MahjongUtil/blob/d65aa33359c3691f34e23d723956e83abb510737/readme.txt)

```sh
mahjong_test_dir="$(mktemp -d)"
clang++ -std=c++17 -O2 -Wall -Wextra -Werror \
  engines/kagari/saori/mahjong_util/module.cpp \
  engines/kagari/saori/mahjong_util/test_mahjong_util.cpp \
  -o "$mahjong_test_dir/test_mahjong_util"
"$mahjong_test_dir/test_mahjong_util"
```

テストは作者例の `Value0`、鳴きと槓、1・13・14・15枚の手、不正な入力、牌順を変更した500手、清一色の打牌・ツモ候補、計算上限に達した次の呼び出しを確認します。
