# 公式YAYA最新版のmacOSエンジン

2026-12-06に確認した公式安定版 **Tc608-8**（2026-12-05公開）を使用します。固定コミットは `985f90e8d014a55bb8c1a86ab085e4a25fd05ada` です。[公式リリース](https://github.com/YAYA-shiori/yaya-shiori/releases/tag/Tc608-8) · [固定コミット](https://github.com/YAYA-shiori/yaya-shiori/commit/985f90e8d014a55bb8c1a86ab085e4a25fd05ada)

```sh
python3 engines/yaya/build.py
python3 engines/aya/build.py
python3 engines/yaya/package.py --destination /absolute/engine-stage
```

`build/engines/yaya/libyaya.dylib` と `build/engines/aya/libaya5compat.dylib` はmacOS 13以降を対象とするUniversal2です。`--arch arm64` / `--arch x86_64` と `--output` / `--cache` も指定できます。既存Apple Command Line Toolsを標準でコマンド単位選択します。別toolchainは `--developer-dir` で指定します。Xcodeの利用規約への同意やsystem設定の変更は行いません。

Ourin独自の `yaya_core` を更新・置換するものではなく、公式C++ interpreterを独立したSHIORIエンジンプラグインとしてビルドします。公式POSIX Makefileと5つのサブモジュールを使い、リビジョンと取得アーカイブのSHA-256を `UPSTREAM.json` へ固定します。キャッシュはハッシュで識別し、内容が一致する旧形式のキャッシュも利用できます。ソースはCP932/CRLFを保持し、公式MakefileのUTF-8変換でコンパイルします。標準ライブラリ以外の動的依存はmacOSのlibiconvです。

## 移植境界とABI

`multi_loadu(char*, long) -> long`、`multi_request(long, char*, long*) -> char*`、`multi_unload(long) -> int` を使い、ABIは `yaya` と明示します。正のC long instance IDごとにVMを保持し、load/request入力はengineへ所有権を渡します。応答はhostがfreeします。旧single APIで複数ghostを同じVMへ上書きしません。

POSIXの正常なrequest経路では、受領バッファを文字列へコピーした直後に解放します。無効なmulti IDの入力も同じ境界で回収します。parser、VM、組み込み関数は変更せず、バージョン応答には公式の `GETSETTING(0)` を使います。AYA5構成のファイル名探索は[AYA5互換variant](../aya/README.md)を参照してください。

`LICENSE`（BSD-3-Clause）、AYA5原本のghost用途ライセンス、各依存の全文・noticeを出力の `licenses/` へ保持します。原本Windows DLLや配布ghostをパッケージへ含めません。`BUILD.json` は実compiler・CPU・最低OS指定・移植差分・成果物hashを記録します。

## 検証の範囲

`example/` は実parser/VMを使う自作辞書です。versionは固定文字列ではなく公式の `GETSETTING(0)`、nameは `GETSETTING(3)` から取得します。GET/NOTIFY、日本語・emoji、正規表現、変数保存、再ロード、別process、複数VMの独立性とCP932も確認します。公式 `tests/posix_smoke.c` は未改変のまま出力に保持し、公式の機能差分試験として実行できます。

AYA/YAYAは辞書がrequest関数とSHIORI protocol応答を実装します。出力wireの文字コードは `charset.output` 設定に従うため、Shift_JIS辞書の検証ではホスト側wire設定も一致させます。Windows専用API、任意のWindows SAORI、全第三者ghost、Intel実機・古いmacOS実機の互換性まで検証済みとは扱いません。
