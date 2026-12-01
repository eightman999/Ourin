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

CP932で電文を送受信する辞書には `charmode=Shift_JIS` と `arguments=["--load-path-charset","CP932"]` を組み合わせます。ホストが変換するのはディレクトリの文字コードです。辞書内に記述されたWindowsパスや追加DLLをmacOS用に変換する機能はありません。Luaはファイル操作を含む標準ライブラリを持つので、第三者製の辞書を検証する場合はOSで分離した使い捨ての環境を使います。

`example/` はOurin側で作成した検証辞書です。実Luaの版、辞書のモジュール探索、UTF-8・CP932の応答、エラー後の継続、通常終了と途中EOFでの保存、別プロセスでの復元を試験します。作者の旧配布一覧には「山茱萸しゃしゃぶ」と「スチームにしき」があります。配布アーカイブと利用条件は確認できておらず、実作品の互換性は未確認です。作者のtkytkコードと配布物は取り込んでいません。[作者の旧配布一覧](https://web.archive.org/web/20140910001504/http://kinoko.pw/ukagaka/)
