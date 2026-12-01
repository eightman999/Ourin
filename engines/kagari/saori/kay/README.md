# Kay SAORI for KAGARI

「盤上の隅っこで」1.0.0 のバックギャモンで使うSAORI要求を実装しています。固定NARの SHA-256 は `7f619f3267b8a92172234822f5d405fce1fd2d96c276828e8497165c6c9c03a4` です。同梱DLLの SHA-256 は `81c1c703fc96c1a8fb253a2010441e9a22b885ec2c78cb2d6ec1a48cf05521a3` で、作者の2022年のDLL導入コミットにあるGit blobと一致します。[公式NAR](https://github.com/Tatakinov/banjou_no_sumikko_de/releases/download/1.0.0/banjou_no_sumikko_de.nar) [DLL導入コミット](https://github.com/Tatakinov/banjou_no_sumikko_de/commit/16d302231ed866c1e79a53fa2cd493b6a3e923f5)

固定NARのKay同梱物はWindows DLLだけです。`LICENSE.Kay.txt` は後日公開された作者リポジトリのKay MIT通知をGit blobで照合した原文です。作者の公開フォルダには新版DLL、モデル3本、Eigen等の通知もあります。この実装は盤のルールと互換要求から独立に記述し、外部モデルやDLLを読み込みません。[MIT原文](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/4305ff86b7d6dab427e91fc0e11c4eca10de799d/ghost/master/saori/kay/LICENSE.txt) [公開フォルダ](https://github.com/Tatakinov/banjou_no_sumikko_de/tree/4305ff86b7d6dab427e91fc0e11c4eca10de799d/ghost/master/saori/kay)

| 要求 | 応答と状態 |
| --- | --- |
| `init` | 204。標準の15枚配置と手番を初期化します。 |
| `move,from1,die1,…,from4,die4` | 200と `Result: True` で確定します。起点1～24は手番側からの座標、25はバー、0は着手なしです。全0でも一手番進みます。盤面上不可能な手は `Result: False` で、引数の形式・範囲違反は400です。どちらも盤面と手番を保持します。 |
| `search,予算,die1,die2` | 200と評価値、`Value0`～`Value3` の `from,die`。実着手を先頭から並べ、使わないスロットは `0,0` で埋めます。手番と盤面を保持します。 |

バーの駒から先に戻し、相手の駒1枚を打つとバーへ送ります。相手の駒が2枚以上ある点は閉じています。全駒がホームにあるときにベアオフし、より遠い駒がなければ一番遠い駒に過大な目を使えます。`search` は使用できる目を最大限使います。異なる出目を両方使えず、各目を単独では使える場合は大きい目を使います。ダブルは最大4手です。探索予算は同じ合法性の候補間の評価に適用します。CPUは駒の残り距離などから独自に判断し、表示される数値はその評価から作った目安です。旧CPUの個別手・勝率は未照合です。固定Luaは先に15枚を上げた側の勝利とし、1点先取で終了します。[USBGF公式ルール](https://usbgf.org/backgammon-basics-how-to-play/) [作者の対局進行](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/talk/game/backgammon/server.lua)

固定Luaでは、白の残り1枚が8、白視点の5に黒2枚、出目が1と2のとき、白は8から7へ進めて2をパスできます。公式ルールでは大きい目を使い、8から6へ進めます。`move` に届くのは実際に使った目だけなので、送られた着手を盤面に同期します。固定Luaのベアオフ直後の取消にも静的な反例があります。盤面配列には点0がなく、取消時に `p[c][0] - 1` を計算します。どちらも作者Lua側の操作です。[作者の盤面実装](https://github.com/Tatakinov/banjou_no_sumikko_de/blob/1.0.0/ghost/master/lib/backgammon_player/init.lua)

```sh
kay_test_dir="$(mktemp -d)"
clang++ -std=c++17 -O2 -Wall -Wextra -Werror \
  engines/kagari/saori/kay/module.cpp engines/kagari/saori/kay/test_kay.cpp \
  -o "$kay_test_dir/test_kay"
"$kay_test_dir/test_kay"
```

独立チェックは各駒を個別に追跡し、使用可能な出目の組み合わせを列挙します。固定シード24局で両陣営の終局、パス、バー、ヒット、大小のベアオフ、最大手数、片目優先を照合します。短い探索予算でも合法性を同じ基準で照合します。

通常ビルドに同梱したKAGARIを使い、作者NARの作業コピーでメニュー選択、駒のクリック、ダイスの交換・確定、CPUの応手から終局まで確認しました。白が375手番で勝利し、881回の駒移動と各ターンの盤面を別のルールモデルと照合しました。実応答から開始、着手、終局の表示をOurinのAppKitウィンドウで確認し、最初の着手では盤面の画素と当たり判定も比較しました。Win32版CPUの手順と勝率は別に検証が必要です。
