# 里珠 RISHU/Proxy ランチャー

ゴーストの descript.txt が `shiori,rishu_proxy.dll` を指定すると、Ourin は同梱の `Contents/Helpers/ourin-rishu` から `ghost/master` 内の `rishu_remote.pl` を起動します。ランチャーは macOS の Perl を埋め込み、Windows DLL を読み込みません。ゴースト内の Perl ソースは通常どおり読み込めます。ゴーストが持ち込んだネイティブ拡張の実行は許可していません。

ランチャーは Perl の初期化前に macOS のプロセス制限を適用します。読み書きできるのは対象ゴーストの `ghost/master` です。Perl の起動に必要なシステムパスは読み取り専用です。TCP の接続先は Ourin が割り当てた一つのループバックポートに限ります。待受、外部への接続、プロセスの生成、対象外のファイル操作を拒否します。制限を適用できなかった場合はゴーストを起動しません。

RISHU/1.1 の `PROXY LOAD`、`PROXY REQUEST`、`PROXY UNLOAD`、`PROXY EXIT` を使用します。`Directory` は UTF-8 の macOS パスとして渡し、SHIORI 要求は Shift_JIS または UTF-8 として処理します。送受信は最大 1 MiB、起動期限は既定で 5 秒です。終了時は `UNLOAD` で保存する時間を設け、`EXIT` を送信した後も応答しないプロセスは期限付きで回収します。

## ビルド条件

選択した macOS SDK に、ビルド OS の `/usr/bin/perl` に対応する `perl.h` と `libperl.tbd` が必要です。ランチャーはそのシステム Perl ABI に動的リンクします。生成される Mach-O の既定の下限は macOS 11.0 ですが、実行先にはリンク時と互換の `libperl.dylib` が必要です。異なる ABI の OS 向けには対応する SDK と OS の組み合わせで再ビルドしてください。

macOS 26.7.3（25G342）、SDK 27.2、システム Perl 5.34.1 でビルドし、arm64 と x86_64 のスライスを確認しました。隔離と動作の試験は arm64 で実施しました。

## テスト

リポジトリのルートから実行します。

```sh
python3 engines/rishu/build.py
python3 engines/rishu/tests/test_launcher.py build/engines/rishu/ourin-rishu
xcodebuild -project Ourin.xcodeproj -scheme Ourin test -only-testing:OurinTests/RishuProxyTests
```

隔離テストは信頼済みの Perl スクリプトを一時ディレクトリに生成します。割り当てた TCP ポートへ接続できること、別の待受ポート、外部ファイル、受信待受、子プロセス、継承したファイル記述子、シンボリックリンクを利用できないことを確認します。ホストがループバック待受と macOS のプロセス制限適用を許可する環境で実行してください。Swift の試験は通常のランタイム選択、通信、タイムアウト、子プロセス回収、不正なパスを確認します。

2026-12-02 に Nayuki 2.17 NAR の使い捨てコピーを、同じ隔離ランチャーで試験しました。日本語と絵文字を含むディレクトリで `descript.txt` から通常のランタイム選択を通して二度起動し、初回起動、通常起動、ダブルクリック、終了で Sakura Script が返ること、終了時にレジストリが保存されること、各ランチャープロセスが回収されることを確認しました。[作者配布の Nayuki 2.17 NAR](https://web.archive.org/web/20060728102655id_/http://temp.nayuki.sherry.jp/Nayuki_217.nar)
