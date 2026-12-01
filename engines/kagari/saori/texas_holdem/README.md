# TexasHoldemUtil for KAGARI

「盤上の隅っこで」1.0.0 の `TexasHoldem` は `saori/TexasHoldemUtil/TexasHoldemUtil.dll` を指定します。Ourin のモジュールは作者の MIT 版 `estimate.cc` と `estimate.h` を固定し、KAGARI の SAORI ブリッジから呼びます。配布版はモデルファイルを必要としません。[作者の固定ソース](https://github.com/Tatakinov/TexasHoldemUtil/tree/d9faa40c01f86319507088881a5af6e937b0f627)

`UPSTREAM.json` にコミット、配布 ZIP と MIT ライセンスの SHA-256 を記録しています。[盤上の隅っこで 1.0.0 の公式 NAR](https://github.com/Tatakinov/banjou_no_sumikko_de/releases/download/1.0.0/banjou_no_sumikko_de.nar) の `LICENSE` は固定ソースと一致します。検証に使った Windows DLL の SHA-256 は `ce72ccacb4b04fd2346ed39905af2de7b13563588552a90f6bd3735a5cc44875` です。

- `hand` は 2〜7 枚を取り、役の番号を `Result` に、比較に用いるランクを `Value0` から返します。作者のランク値を維持します。4 枚のターン盤面がツーペアまたはフォーカードで残りのランクがない場合、存在するランクだけを返します。
- `estimate` はコミュニティカードの枚数と内容、参加人数、既知の手札を取ります。未指定の手札は元の 1,000 回のシミュレーションで補います。`N0` や末尾の片方省略、作者例の重複カードを受け付けます。同着は元の実装と同じく勝ちに含みます。
- `GET Version` と通信文字コードは共通ブリッジが処理します。必須ヘッダーに当たる引数が欠ければ 400、不正なカード表記や範囲外の枚数は `Result: -1` を返します。推定用乱数の共有状態はモジュール側で直列化します。

`port.patch` は名前空間の分離、可変長のランク列比較、キッカーなしの部分手札を扱います。ビルドには上流分類器と Ourin の C++ アダプターを使います。

```sh
python3 engines/kagari/saori/texas_holdem/build.py \
  --arch arm64 --cache /tmp/ourin-saori-cache --output /tmp/ourin-texas-test --test
```

ビルドは `libtexas_holdem.a` と `LICENSE.texas_holdem.txt` を生成します。macOS 13 を対象に `arm64` と `x86_64` を指定できます。`--test` は作者の無改変ワイヤ実装を別にコンパイルし、9 種の役、ランダム手札との差分、順序不変、既知の勝敗と Monte Carlo の推定範囲を確認します。
