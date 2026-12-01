# KAGARI の Connect6（Mio）互換モジュール

「盤上の隅っこで」が `saori.conf` で指定する `connect6,saori\mio\mio.dll` を、KAGARI のネイティブ SAORI として処理します。15×15の盤面、合法手、勝敗、CPU探索は Tatakinov の MIT 実装を使用します。各モジュールに独立した盤面と乱数状態を持たせ、詰み探索のキャッシュは探索1回の中で使い切ります。

固定コミットは `5a67d02dddd8736e8d66b207ba2f0280964265ae`、ソースアーカイブの SHA-256 は `6cb67a868115092eb4358e85dc8154117b11b0322c1b0fe7d3fdbf054e1c83b8` です。ビルドはMITライセンスを成果物と一緒に出力します。 [作者の固定コミット](https://github.com/Tatakinov/connect6_mio/commit/5a67d02dddd8736e8d66b207ba2f0280964265ae)

| コマンド | Result | Value |
| --- | --- | --- |
| `init` | 空 | |
| `board` | マスを行順で列挙した `0,1,2,` 形式 | |
| `put x y` | `true` | |
| `teban` | `Black` / `White` | |
| `genHits` | 空きマスの個数 | Value0以降に行順の `x,y` |
| `search [factor]` | `15*y+x` | Value0 に `x,y`、Value1 に探索スコア |
| `isGameOver` | `True` / `False` | Value0 に `Black` / `White` / `Draw` / `Continue` |

座標は0始まりです。作者の探索深度1を維持し、`factor` を1〜8に丸めます。不正座標、使用済みマス、終局後の着手は400、終局後の探索は204です。上流の探索が有効手を返さない途中局面では、行順の先頭の合法手を返します。乱数による手の選択順は実行ごとに変わります。

## ビルドと試験

macOS 13+向けの静的ライブラリ `libmio.a` と `LICENSE.mio.txt` が生成されます。初回に固定アーカイブを取得します。オフライン環境では、上記SHA-256のアーカイブを事前にキャッシュへ `connect6_mio-5a67d02dddd8736e8d66b207ba2f0280964265ae.tar.gz` として配置します。

```sh
arch="$(uname -m)"
work="$(mktemp -d)"
python3 engines/kagari/saori/connect6/build.py --arch "$arch" --cache "$work/cache" --output "$work"
clang++ -std=c++17 -O2 -mmacosx-version-min=13.0 \
    engines/kagari/saori/connect6/test_connect6.cpp "$work/libmio.a" -o "$work/test_connect6"
"$work/test_connect6"
```

試験は盤面分離、不正操作による状態の保持、4方向の勝利、固定シードのランダム対戦16局、CPU同士の1局を検証します。各対局で着手順、合法手一覧、盤面と勝敗を別実装の規則と照合します。

macOS 26.7.3 上の arm64 と Rosetta 2 の x86_64 で、この単体試験を実行しました。2026-12-02 には作者配布の「盤上の隅っこで」1.0.0も、使い捨てコピーを独立したプロセス制限下で通常のKAGARIから起動しました。メニュー、プレイヤーのマス選択、白のCPU探索、着手後の盤面描画命令、11手目の白勝ち、終了を含む48件のSHIORIイベントを確認しました。 [作者配布のNAR](https://github.com/Tatakinov/banjou_no_sumikko_de/releases/download/1.0.0/banjou_no_sumikko_de.nar)
