# Cocoa SAORI for KAGARI

「盤上の隅っこで」1.0.0 が指定する `saori/cocoa/cocoa.dll` をKAGARIの組み込みSAORIに対応付けます。盤と手番はロード単位で保持します。作者の公開仕様と公式ルールに基づく独立実装です。 [同梱API仕様](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/saori/cocoa/README.txt) [公式ルール](https://www.worldothello.org/about/about-othello/othello-rules/official-rules/english)

`board` は左上を `0,0` とする行優先の64マスを返します。`genMoves` も行優先です。`isPass` は相手だけが着手できる時に `True` となり、双方着手不能の時は `isGameOver` が黒白の石数を返します。実Luaはパス判定を終局判定より先に行います。 [対局のLua](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/talk/game/othello/game.lua)

`move` は盤面を保持して座標と評価値を返します。既定の探索深さは9です。探索が60万ノードに達した場合は最後まで計算できた深さの手を返します。元のWindows DLLの応手、評価値、仕様に記載のない応答は未照合です。

```sh
cocoa_test_dir="$(mktemp -d)"
clang++ -std=c++17 -O2 -Wall -Wextra -Werror \
  engines/kagari/saori/cocoa/module.cpp engines/kagari/saori/cocoa/test_cocoa.cpp \
  -o "$cocoa_test_dir/test_cocoa"
"$cocoa_test_dir/test_cocoa"
```

独立した配列実装と64局の合法手、盤面、強制パス、終局の石数を比較します。空き51マスでの終局と、空き5マスでの総当たり探索との一致も確認します。
