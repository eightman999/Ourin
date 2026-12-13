# satori_core

Ourin用のSATORI helperです。固定した`ukatech/satoriya-shiori`をプロセス内へ静的リンクし、Swift側とはUTF-8 JSON Lines、SATORIとはCP932 SHIORI wireで通信します。

## Build

```bash
./build.sh
```

生成物は`build/satori_core`です。macOS 11以降向けの`arm64/x86_64` Universal 2としてビルドします。CMake 3.20以上とnlohmann/json 3.11以上が必要です。iconvはmacOSのシステムライブラリを使用します。

## Commands

- `ping`: helper疎通確認
- `load`: ghost rootをロードし、SHIORI probeまで成功した場合のみ成功
- `request`: `method`、`id`、`headers`、`ref`をSATORIへ送信
- `unload`: SATORIの終了処理とsavedata保存を完了

stdoutはJSON Lines専用、上流の診断出力はstderrです。1 helper processを1ゴーストへ割り当てます。

## SAORI の呼び出し

`load` に `"host_saori":true` がある場合、内蔵・ネイティブの処理で解決できないモジュールをホストへ問い合わせます。要求への最終応答の前に、`host_op` が `saori` の JSON 行を 0 回以上出力するため、ホストはその都度応答してください。指定を省略した既存の JSON Lines クライアントでは、この問い合わせはありません。

- 要求の `operation` は `open`、`execute`、`close` のいずれかです。`module` は辞書位置からの相対名、`arguments` は空文字も保持する文字列配列、`local` は里々側のローカル判定です。
- ホストは `status` を返します。200 の場合は `result` と `values` を添えます。疎な `ValueN` の空きは空文字になります。
- Ourin では元の SHIORI 要求と SAORI の両方がローカルの場合だけ実行します。里々から YAYA の SAORI を使う場合は内蔵 YAYA で辞書を処理します。シェルのバルーン位置調整は一時コピーに限定し、配布された `descript.txt` を上書きしません。
UTF-8辞書の先頭BOMを読み飛ばし、CP932で表現できない文字は上流と同じく空白へ変換します。Unicodeを完全に保持する実装ではありません。不正な文字列は変換エラーとして扱い、辞書ファイル自体は書き換えません。

ビルド後の回帰検証は、リポジトリルートで `python3 -m unittest discover -s satori_core/tests -p 'test_encoding.py' -v` を実行します。

上流情報とローカル変更は[UPSTREAM.md](UPSTREAM.md)と[PATCHES.md](PATCHES.md)を参照してください。
