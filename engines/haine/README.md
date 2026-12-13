# Crave The Grave（Haine）v1.5.3

[配布版の Haine.nar](https://github.com/apxxxxxxe/Haine/releases/tag/v1.5.3) を Ourin で動かすための、ローカルビルド用 SHIORI プラグインです。[同じ版の Rust ソース](https://github.com/apxxxxxxe/Haine/tree/20c204d7f4cf3ea988a9fbe34663f2ab320bc94d/ghost/master) からイベント処理をビルドし、Ourin の SHIOLINK 子プロセスで実行します。通常のエンジン一括配布には含めていません。

## 導入

1. macOS で Xcode、Python 3、Rust と Cargo（確認した版は 1.92.0）を用意します。リポジトリのルートで `python3 engines/haine/build.py --check` を実行します。初回はソースと依存パッケージを取得します。キャッシュが揃っていれば `--offline` も使えます。
2. 開発版の Ourin で「プラグインを探す・管理…」→「SHIORIエンジン」→「プラグインを導入…」を開き、`build/haine/packages/haine.plugin` を選びます。Windows DLL の許可は不要です。
3. Ourin に配布版の `Haine.nar` を導入します。導入済みならゴーストを再起動します。吹き出しをクリックして初回の会話を進めたら、ハイネの頭をダブルクリックして「話の続き」を選びます。[初回の操作](../../docs/USER_GUIDE_ja-jp.md#crave-the-grave-haine) · [English instructions](../../docs/USER_GUIDE_en-us.md#crave-the-grave-haine)

プラグインの対象は macOS 13 以降です。Apple Silicon で arm64 と Rosetta 2 経由の x86_64 を確認しました。Ourin 本体のビルドには[プロジェクトの手順](../../README.md)を使います。

### 両方の CPU に対応させる場合

Apple Silicon の Mac に Rust の `aarch64-apple-darwin` と `x86_64-apple-darwin` の両ターゲットを用意します。Intel 向けのテストには Rosetta 2 が必要です。次のコマンドで両方を検証し、`build/haine-universal/packages/haine.plugin` を生成します。

```sh
python3 engines/haine/build.py --arch universal2 --check --output build/haine-universal
```

## 対応範囲と保存

- ビルド時に上流ソースと依存関係を照合し、起動時にゴーストの `haine.dll` を [UPSTREAM.json](UPSTREAM.json) の SHA-256 と照合します。DLL が変わる更新には対応するソースの再検証と再ビルドが必要です。NAR や DLL 自体は書き換えません。
- `port.py` は一時作業ディレクトリで Windows 用の呼び出し口、ローカル時刻の取得、保存の書き込み処理を差し替えます。イベント本体は上流の実装を使います。通信とプロセスの隔離には Minato と共通の実装を使います。
- 正常な終了要求 `*U:` で導入先の `ghost/master/vars.json` に保存し、前回分を `vars.json.bak` に残します。異常切断時は保存しません。読み込みに失敗したときやバックアップだけが残っているときは、両方を保全して起動を中止します。起動時には同じ場所の `haine.log` が作り直されます。

## 検証

`--check` では Rust のテストと、生成した子プロセスを使う [SHIOLINK テスト](test_shiolink.py) を実行します。「邂逅」全 3 話の応答、通常メニューの解放と再起動後の維持、別版の拒否、途中切断時の保存抑止、破損ファイルの保護を確認します。

Ourin のウィンドウと入力経路を使うテストには配布版 NAR と空の一時フォルダが必要です。

```sh
TEST_RUNNER_OURIN_TEST_BASE_DIR="$(mktemp -d)" \
TEST_RUNNER_OURIN_HAINE_NAR="$HOME/Downloads/Haine.nar" \
TEST_RUNNER_OURIN_HAINE_PLUGIN="$PWD/build/haine/packages/haine.plugin" \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -only-testing:OurinTests/HaineTests -parallel-testing-enabled NO test
```

[HaineTests](../../OurinTests/HaineTests.swift) は初回の 23 回のページ送り、再起動後のパーツの重なり、頭の当たり判定とダブルクリック、メニューからの会話再開を確認します。テスト中のみ、長いトークの明示的な待ち時間を短縮します。`TEST_RUNNER_OURIN_HAINE_CAPTURES` に既存の出力フォルダを設定すると、確認用のウィンドウ画像も保存できます。[動作確認の範囲](../../docs/COMPATIBILITY_CURRENT_ja-jp.md)
