# 作者原本の文5.8

umeici が公開した文5.8.0.240を、同梱のPOSIX Makefileと `load`、`request`、`unload` からビルドします。設定ファイルは `aya5.txt`。配布当時の既定の文字コードはShift_JIS（CP932）です。原本の配布許可はソースZIP内の `readme.txt` にあります。 [作者のソースZIP](http://umeici.onjn.jp/files/aya5_240.zip)

`UPSTREAM.json` にソースZIP、Boost.Regex 1.92.0とそのライセンス、検証用NARの取得先とSHA-256を記録しています。 `port.py` は現行C++の構文とBoost.Regex APIへ調整し、POSIXの入力解放、短いDLL識別データ、終了フックの扱いを修正します。Boost.Regexの独立ヘッダを使うため、ビルド時のHomebrewと実行時のBoostライブラリは不要です。

## ビルドと合成辞書の試験

macOS 13以降、macOS SDK、Python 3.9以降が必要です。

```sh
work="$(mktemp -d)"
python3 engines/aya5-original/build.py --arch universal2 --cache "$work/cache" --output "$work/out"
python3 engines/aya5-original/test_original.py "$work/out"
```

出力は `libaya5original.dylib` と静的リンクの `aya5-original-shiolink`、`UPSTREAM.json`、`BUILD.json`、作者・Boost・MT19937のライセンス文書です。 `--arch` は `arm64` と `x86_64` も指定できます。配布元へ接続できない場合は、固定ハッシュと一致する取得済みファイルを `--cache` に置きます。

dylibはHGLOBAL互換の所有権規則を使います。呼び出し元が `malloc` したロードパスと要求は処理系が解放し、返却バッファは呼び出し元が解放します。処理系のグローバル変数は1ライフサイクルを保持します。通常はゴーストごとにSHIOLINK子プロセスを立てます。

子プロセスは `*L:`、`*S:`、`*U:` を使います。既定では `*L:` のパスをUTF-8で受け取り、`--load-path-charset CP932` を指定した場合だけパスを変換します。SHIORI本体は元の文字コードのまま渡し、明示終了とEOFの両方で変数を保存します。要求・応答は最大1 MiBです。実行ログは標準エラーへ出します。

合成辞書では起動時のバージョン、CP932拡張文字の往復、正規表現、同時に開いた2つのゴーストの変数分離、不正パスと容量上限、明示終了と要求途中のEOFからの保存を確認します。
macOS 26.7.3のarm64とRosetta 2のx86_64で確認しました。

## 実NAR試験

2026-12-02に、作者の「紺野あやめ」文5.8版の使い捨てコピーを、arm64のdylibとSHIOLINK実行ファイルで独立したOSプロセス制限内から試験しました。通常起動、頭のダブルクリック、トーク、終了で桜スクリプトが返り、dylibでは初回起動も確認しました。両経路とも終了時に一時コピーへ `aya5_variable.cfg` を保存し、NARの原本は同一ハッシュです。 [作者の紺野あやめNAR](http://umeici.onjn.jp/files/konnoayame_v5p8.nar)
