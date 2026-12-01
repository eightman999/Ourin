# tkytk の macOS互換ホスト

tkytkの公開版で確認できるLua呼び出し規則を、OurinのSHIOLINK子プロセスで独立実装しています。DLLが指定する辞書ディレクトリの `index.lua` をLua 5.2.3で実行し、同じディレクトリの `?.lua` を `require` の探索先とします。`load(ディレクトリ)` の後、`request(SHIORI電文)` と `unload()` を呼びます。`request` のバイト列はLuaへ直接渡し、応答はOurinの共通SHIORI処理で解釈します。[作者の固定版ソース](https://github.com/kinokon/tkytk/blob/898c887020d472ca09bfbfc0ec1d4328a9721bbf/tkytk/dllmain.cpp)

```sh
python3 engines/tkytk/build.py
python3 engines/tkytk/test_host.py -v
```

標準出力先は `build/engines/tkytk` です。`--output`、`--arch arm64` または `--arch x86_64`、取得済みの公式アーカイブを使う `--lua-archive` を指定できます。Luaは公式公開のSHA-256で照合して静的リンクし、ライセンス全文を `LICENSE.lua.html` に保存します。[Lua公式配布](https://www.lua.org/ftp/) · [Luaライセンス](https://www.lua.org/license.html)

手動で関連付ける場合は、検証用コピーで `tkytk.dll` と同じ階層の `SHIOLINK.ourin.ini` に次を指定できます。

```ini
[SHIOLINK]
module=tkytk.dll
executable=/absolute/path/to/build/engines/tkytk/tkytk-shiolink
arguments=[]
charmode=UTF-8
```

CP932で電文を送受信する辞書には `charmode=Shift_JIS` と `arguments=["--load-path-charset","CP932"]` を組み合わせます。SHIOLINK接続時の自動変換はLOADで渡されるディレクトリの文字列に適用します。電文の変換は辞書から下記の関数を呼び出します。辞書内に記述されたWindowsパスや追加DLLをmacOS用に変換する機能はありません。Luaはファイル操作を含む標準ライブラリを持つので、第三者製の辞書を検証する場合はOSで分離した使い捨ての環境を使います。

旧配布物が使う `reqparse` はSHIORI要求から `command`、`version` とヘッダーのテーブルを作ります。`encoding` と旧名の `conv_enc` は文字列、変換元、変換先を取り、UTF-8・CP932（Shift_JIS）・EUC-JP・ISO-2022-JPを変換します。対応外または変換不能な入力は `nil` を返します。[作者の固定版ソース](https://github.com/kinokon/tkytk/blob/898c887020d472ca09bfbfc0ec1d4328a9721bbf/tkytk/dllmain.cpp)

`example/` はOurin側で作成した検証辞書です。実Luaの版、辞書のモジュール探索、UTF-8・CP932の応答、エラー後の継続、通常終了と途中EOFでの保存、別プロセスでの復元を試験します。`test_host.py` は旧要求テーブルと文字コード変換も検証します。

Common Crawlの2018年保存版から、作者配布の `shashabu_120226.nar` と `tkytk_130221.nar` を確認しました。「山茱萸しゃしゃぶ」は未改変の辞書をOS隔離下で2回ロードし、起動、Head・Bustのクリック、終了応答と解放を確認しました。`OnInitialize` は辞書内のLuaエラーで500を返します。2013年の作者サンプルは `load()` が値を返さないためロードに失敗しました。[作者の旧配布一覧](https://web.archive.org/web/20140410174703/http://kinoko.pw/ukagaka/) · [Common Crawl保存索引](https://index.commoncrawl.org/CC-MAIN-2018-51-index?url=kinoko.pw%2F%2A&output=json&filter=status%3A200)

「スチームにしき」は作者の `type-02_121114.nar` で初回・通常起動、頭・両目・顔のクリック、終了、別プロセスでの保存復元をOS隔離下で確認しました。通常のNARインストーラで導入し、起動とクリック時のキャラクター窓とバルーンも表示しました。2014-02-08更新版は未取得です。[作者配布の保存版](https://web.archive.org/web/20121115021734id_/http://wota.zbz.bz:80/tkytk.html)
