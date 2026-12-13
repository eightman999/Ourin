# SHIORIエンジンプラグイン

2026-12-13。SHIORIの追加実装と、その実行環境をまとめて導入するための `.plugin` パッケージです。Finderでは1項目として表示され、展開せずにOurinへ導入できます。

今回のローカル版では **実行用21個** を検証しました。公式YAYA Tc608-8、同版のAYA5互換、作者原本の文5.8.0.240、tkytk、Pasta、Minatoを含みます。開発用サンプル5個はこの数に含めていません。

通常のYAYA・里々やmacOS 13以降の華和梨は内蔵版でも起動できます。追加の栞の導入にWineやWindows DLLの実行許可は不要です。WindowsのDLL自体を使う場合は[個別に実行を許可する方法](../engines/windows-dll/README.md)を参照してください。

## Ourin・栞・MAKOTO・SAORIの役割

Ourinは、SSPに相当する**ベースウェア本体**です。クリックや時刻のイベントをSHIORIへ送り、返ってきた桜スクリプトを解析して文字・表情・画像・アニメーションへ反映します。YAYAなどのSHIORIは、辞書から応答を作るエンジンです。この`.plugin`はそのSHIORIを追加する仕組みです。

表示前の順序は「SHIORI応答 → 環境変数展開 → 同じSHIORIのOnTranslate → ゴースト側MAKOTO → シェル側MAKOTO → Ourinで桜スクリプト再生」です。MAKOTOは任意の変換器で、すべてのSHIORI要求を中継する必須部品ではありません。

SAORIは主にSHIORIから必要時に呼ぶ補助機能です。Ourin本体からイベントを受け取るPLUGINイベントAPIとも区別します。SAORIやMAKOTOのWindows DLLも、macOSで利用可能な実装や接続経路が必要です。

## 導入

1. Ourinの「プラグインを探す・管理…」を開き、「SHIORIエンジン」を選びます。
2. 「プラグインを導入…」で、生成した `kawari.plugin` などのファイルを選びます。
3. 対象ゴーストを再起動します。

原本の「文 5.8（原本）」を使う場合は、導入済みエンジンの「ゴーストに使用…」で対象フォルダを選び、ゴーストを再起動します。割当はOurin側の設定へ保存し、「自動選択に戻す…」で解除できます。複数のエンジンやemoのvariantも同じ方法で切り替えます。元の辞書・descriptorには書き込みません。

追加先はOurinの基準フォルダ内の `shiori-engines/<id>.plugin/`。通常は `~/Documents/Ourin/shiori-engines/` です。テストでは `OURIN_TEST_BASE_DIR`、エンジン探索だけの指定には `OURIN_SHIORI_ENGINE_PLUGINS` を使えます。導入処理は既存IDを上書きしません。インポート時にはbundle情報・engine.json・相対パス・パッケージ外へのsymlinkを検証し、コピー後にも確認します。旧形式のフォルダとZIPの導入にも対応します。

ゴーストの `descript.txt`、辞書、元のWindows DLLを変更しません。ゴースト自身のmacOSモジュールと `SHIOLINK.ourin.ini` を優先します。通常のDLL名から追加エンジンを選び、汎用の `shiori.*` / `SHIOLINK.*` は辞書マーカー・元のコマンド指定も照合します。複数候補が一致した場合は推測で選びません。

## パッケージの範囲

| パッケージ | 内容 |
|---|---|
| YAYA Tc608-8 | 公式版と固定の5依存から生成。Universal 2、macOS 13以降、複数インスタンス対応のPOSIX ABI。 [公式リリース](https://github.com/YAYA-shiori/yaya-shiori/releases/tag/Tc608-8) |
| AYA5互換（YAYA Tc608-8） | 同じ公式YAYAを使い `aya.txt` と `aya5.txt` を探索。Universal 2、macOS 13以降。 |
| 文 5.8（原本） | 作者配布5.8.0.240のPOSIXソースから生成。1ゴースト1子プロセス、CP932対応、Universal 2、macOS 13以降。 [ビルドと試験](../engines/aya5-original/README.md) |
| Pasta 0.6.5 | `pasta.dll` を公式PastaのSHIORI 3 ABIへ接続。隔離したSHIOLINK子プロセス、arm64またはx86_64、macOS 13以降。 [ビルドと試験](../engines/pasta/README.md) |
| Minato 0.5.0 | `minato.dll` を固定版のパーサー・VMへ接続。隔離したSHIOLINK子プロセス、arm64またはx86_64、macOS 13以降。Windows専用SAORIを呼ぶ場合はエラーを返す。 [ビルドと試験](../engines/minato/README.md) |
| tkytk | Lua 5.2.3と旧版の `reqparse`・文字コード変換をSHIOLINK子プロセスに同梱。 [ビルドと試験](../engines/tkytk/README.md) |
| なし栞 1.0.4-alpha系（macOS移植） | 許諾された公式mainの実interpreterをSHIOLINK子processで実行。Universal2/macOS13以降、`ghost.json`と保存に対応。上流version応答1.0.0は保持 |
| 華和梨（KAWARI） | 固定上流・正規uka_regexp、Universal2、標準C long ABI |
| Aosora | 固定上流・同梱jsoncpp、Universal2、instance ID付きPOSIX ABI。終了時の保存欠落を境界で修正 |
| aktk / dktrtk / krht | 実mruby / AngelScript / TclとSHIOLINK host。Tcl標準ライブラリも同梱 |
| emo-rs / emo-rs-lua54 | LuaJIT版とLua5.4版。`emo.dll` の自動選択は配布「えも？」で使うLua5.4版 |
| D.N.Proxy / Kanahebi / Rosalind | 実エンジン、コンパイラ・IronPython等の依存、.NET runtimeを同梱。外部dotnet不要 |
| MiyoJS / SanaJK / Sana / phiori | 実エンジンpackageとNode.js / Ruby / Pythonの実行環境・標準ライブラリを同梱 |
| cshiori / shioridll-nim / shiorigo / csaori / lib_skeleton | コンパイル済みの開発用サンプル・通知。任意のWindowsゴーストの代替として自動選択しない |

C/C++/Nim/Goでイベント処理をDLLへコンパイルする形式は、辞書インタープリターと同じ差し替え方では実行できません。個別handlerをmacOSへビルドしたモジュールは従来のNative経路で接続します。SDKのサンプル導入を、その言語で作られた全ゴーストの動作保証として扱いません。

[Crave The Grave（Haine）v1.5.3](../engines/haine/README.md) は作品専用の SHIOLINK プラグインを使います。上記の 21 種とは別に、リポジトリのルートで `python3 engines/haine/build.py --check` を実行し、`build/haine/packages/haine.plugin` を導入してください。プラグインは起動時に `haine.dll` の SHA-256 を照合します。Windows DLL の実行許可は不要です。[初回の操作](USER_GUIDE_ja-jp.md#crave-the-grave-haine) · [動作確認の範囲](COMPATIBILITY_CURRENT_ja-jp.md)

公式YAYAプラグインを導入した場合は、`yaya.dll`を公式Native/XPCエンジンへ接続します。未導入なら従来のOurin独自`yaya_core`を使います。複数候補の一致や指定先の消失では、旧VMへ黙って切り替えません。ゴースト自身のmacOS実装がある場合はそれを優先します。

Nativeエンジンの通信文字コードは、ゴーストの`shiori.encoding` / `shiori.forceencoding`の明示値を優先します。未指定のときだけプラグインの既定値を使い、AYA5互換ではShift_JISに合わせます。辞書の`charset.output`が既定と異なる場合は、対応する通信設定が必要です。

## ローカル生成

```sh
python3 engines/package-plugins.py
```

生成物は `build/engine-plugins/packages/<id>.plugin`。一覧・パッケージ内容のSHA256は `build/engine-plugins/packages.json` です。ZIPは標準では作成しません。転送用のZIPも必要な場合だけ `--archives` を付けると `<id>.plugin.zip` を追加します。このコマンドはユーザーのプロファイルへ導入せず、外部公開もしません。

必要なbuild toolchainと固定依存は各 `engines/<id>/README.md` を参照してください。エンドユーザーの実行時にはHomebrew・開発SDK・言語インストール先を要求しません。初回のローカルビルドには依存の取得と容量が必要です。各groupの生成済みstageは `--stage /absolute/path` を繰り返して再利用できます。

`.plugin` は `Contents/Info.plist` と `Contents/Resources/` を持つbundleです。Info.plistの `OurinShioriEnginePackageVersion=1` でSHIORI用と識別します。単にZIPの拡張子を変更したものではありません。イベント用や他アプリの `.plugin` はこの形式として読み込みません。

`Contents/Resources/engine.json` にはschema 1、ID、種類、実行ファイルまたはmoduleのpayload内相対path、引数、環境変数、DLL名、辞書マーカー、architecture、利用条件を記録します。`{engineRoot}` は導入先の `Contents/Resources`、`{ghostRoot}` は実SHIORIディレクトリに展開します。shell文字列は評価しません。Native ABIは隣接plistで宣言し、XPCの隔離経路を使います。

## 利用条件と未確認範囲

固定revisionとLICENSE/NOTICEをパッケージへ保持します。Aosoraは[上流のsource利用条件](https://github.com/kanadelab/aosora-shiori/blob/b9f6641c58ca4bfdaa775960e4b666c7282339db/license.txt)に従いローカル個人利用用です。aktk・dktrtk・krht・Kanahebi等の許諾未確認分を、再配布可能とみなして公開しません。phioriの許諾表記の不一致も従来の記録を保持します。

Windows 固有 API、任意の SAORI やネイティブ拡張、第三者配布ゴーストすべての動作は保証できません。今回の試験環境は Apple Silicon 上の macOS 26 です。Intel 用の実行には Rosetta 2 を使い、Intel 実機と旧 macOS は未確認です。

## CPU 別の構成

2026-12-13 のローカル開発版では、実行用の 21 種を一つずつ両 CPU 向けに用意しました。旧版の単一 CPU 向けパッケージも引き続き使えます。開発用サンプルと作品専用の栞はこの数に含みません。

| 使う栞 | 実行ファイルの選択 |
| --- | --- |
| 華和梨、Aosora、公式 YAYA、AYA5 互換、なし栞、文 5.8、aktk、dktrtk、krht、tkytk、Pasta、Minato、emo-rs の 2 構成 | 14 種とも Universal 2。macOS が対応する実行コードを選びます。 |
| D.N.Proxy、Kanahebi、Rosalind | 各パッケージに .NET 10.0.16 の `osx-arm64` と `osx-x64` を同梱します。`engine.json` の `architectureExecutables` で Ourin のプロセスと同じ CPU のホストを選び、導入時に両方のパスと実行権限を確認します。 |
| MiyoJS、SanaJK、Sana、phiori | 起動用スクリプトが同梱の Node.js 26.15.0、Ruby 4.0.10、Python 3.14.11 を切り替えます。パッケージの最低 OS は前 2 種が 13.5、後 2 種が 11.0 です。Ourin 本体の最低 OS も適用されます。 |

.NET の実行ファイルが指定する最低 OS は 12.0 です。利用時は [Microsoft がサポートする macOS](https://learn.microsoft.com/ja-jp/dotnet/core/install/macos) も確認してください。実行ファイルの指定だけでは旧 OS での動作を保証できません。CPU や OS の条件を満たさない栞は一覧に表示し、自動選択から除外します。初回起動の上限は phiori が 60 秒、ほかのスクリプト型と .NET 系が 30 秒です。通常の要求期限は個別に設定します。

### 両 CPU 用のパッケージを再生成する

既存の arm64 用パッケージを `$ARM_PACKAGES`、Intel 用にビルドした製品の親ディレクトリを `$INTEL_PRODUCTS`、新しい作業先を `$OUT` とします。華和梨・Aosora・公式 YAYA・AYA5 互換・なし栞には両 CPU を含むビルド済みの成果物を使います。`$DOTNET` は .NET SDK 10.0.401 の `dotnet` です。`$ARCHIVES` には [配布元と SHA-256](../engines/portable_script_runtimes.py) を確認した 6 ファイルを記載の名前で置きます。

`--merge-arm64-packages` は元のビルド記録と各ファイルのハッシュ、辞書の認識条件、ライセンスを検査し、両方のビルド記録を保持します。aktk のビルド用 Ruby と dktrtk の AngelScript は、必要に応じて各ビルダーの `--ruby-version` と `--sdk-version` で指定します。`--adhoc-sign` は作業先へコピーしたバイナリにローカル署名を付けます。

```sh
python3 engines/package-native.py --arch x86_64 --products "$INTEL_PRODUCTS" \
  --merge-arm64-packages "$ARM_PACKAGES" --destination "$OUT/native" \
  --only aktk --only dktrtk --only krht --only tkytk --only aya5-original \
  --only pasta --only minato --only emo-rs --only emo-rs-lua54
python3 engines/package-native.py --only kawari --only aosora --adhoc-sign --destination "$OUT/native"
python3 engines/yaya/package.py --adhoc-sign --destination "$OUT/yaya"
python3 engines/nashi/package.py --destination "$OUT/nashi"
python3 engines/package-dotnet-engines.py --dotnet "$DOTNET" \
  --runtime osx-arm64 --runtime osx-x64 --destination "$OUT/dotnet"
python3 engines/package-script-engines.py --portable-archives "$ARCHIVES" --destination "$OUT/script"
python3 engines/package-plugins.py --stage "$OUT/native" --stage "$OUT/yaya" \
  --stage "$OUT/nashi" --stage "$OUT/dotnet" --stage "$OUT/script" --output "$OUT/pack"
python3 engines/miyojs/verify_plugins.py "$OUT/pack/packages" --packaged-arch arm64
python3 engines/miyojs/verify_plugins.py "$OUT/pack/packages" --packaged-arch x86_64
```

出力先は `$OUT/pack/packages` です。実行試験には対象 CPU の Mac か、Intel 用の確認に Rosetta 2 を利用できる Mac が必要です。上記コマンドはアプリへの導入や公開を行いません。再配布前には各依存の更新状況、利用条件と署名を改めて確認してください。

今回の追加分は[2026-10-30の拡充・検証記録](SHIORI_ADDITIONS_2026-10-30.md)、以前の19パッケージは[初期プラグインの記録](SHIORI_PLUGIN_VERIFICATION_2026-10-29.md)を参照してください。
