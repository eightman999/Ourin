# debeso 互換ヘルパー

Taromati2 が利用する SAORI の SQL 処理を、SQLite 2.8.17 の公開ソースと配布辞書に記載された入出力から実装しています。SQLite 2.1 形式の `debeso.db` を読み書きします。DB は従来の GB18030 互換バイト列のまま保存し、Ourin との通信には UTF-8 を使います。

## ビルドと検証

```sh
python3 engines/debeso/build.py
python3 engines/debeso/tests/test_cli.py build/engines/debeso/ourin-debeso -v
```

`build.py` は既定で macOS 13.0 以降の Universal 2 実行ファイルを生成します。`--arch arm64` または `--arch x86_64` で単一アーキテクチャを選べます。`--cache DIR` で取得先を変更し、既に取得したアーカイブは `--archive FILE` で SHA-256 と Fossil リビジョンを照合して再利用できます。

既定の生成先は `build/engines/debeso` です。実アプリは `Contents/Helpers/ourin-debeso` に実行ファイルを、ライセンスと来歴はアプリのリソースに同梱します。生成物は `ourin-debeso`、`NOTICE.sqlite2-public-domain.txt`、`UPSTREAM.json`、`BUILD.json` です。[SQLite の利用条件](https://sqlite.org/copyright.html)

テストは一時ディレクトリに作る合成 DB を使います。macOS のプロファイル設定を行える親プロセスから起動します。

## プロセス境界

引数は `--ghost-root ABSOLUTE_GHOST_MASTER_PATH` です。ゴーストの `saori/debeso.db` が必要です。起動前に対象 DB とジャーナルの所有者、通常ファイル、リンク数を確認します。起動後の DB 差し替えは再起動が必要です。

標準出力と標準入力は LF 区切りです。起動したら `{"ready":true}` を返します。起動失敗時は `{"ready":false,"error":"…"}` を返して終了します。

| 入力 | 意味 |
| --- | --- |
| `V` | バージョン確認 |
| `Q` | 引数なしの初期化 |
| `Q<TAB>HEX` | SQL 文1件 |
| `Q<TAB>HEX<TAB>HEX` | オプションと SQL 文1件。2番目が空の場合は1番目を SQL 文として扱う |

`HEX` は UTF-8 で符号化した引数の16進表現です。1回の要求で受け付ける SQL は32 KiB、応答は1 MiB、返却値は4,096件までです。要求に対して `{"status":200,"result":"…","values":[]}` を返します。SQL エラーは200応答の負の `result` と最初の `values`、不正な要求形式は400です。EOF で DB を閉じます。

既定と `-r` はランダムな1行の全列、`-f` は全行の先頭列を返します。`-j` を付けると、取得値を SOH（`0x01`）でつないで `result` に入れます。更新文は `result` の `0` を返します。サブクエリや SQL 文内の引用符を SQLite で解釈します。トランザクションは同じプロセス内の複数要求で扱えます。

Worker は SQLite を開く前に macOS のカーネルプロファイルを適用します。許可する書き込み先はゴースト側の DB、ジャーナル、Worker 専用の一時領域です。SQLite の権限確認は対象 DB と一時表への検索・更新・表と索引の操作・トランザクションを許可します。`ATTACH`、`COPY`、任意の `PRAGMA` は拒否します。長い SQL を SQLite の進行チェックで中断します。親プロセスの起動・応答待ちは各3秒を目安に設定します。
