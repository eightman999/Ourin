# 2026-12-01〜02 の互換性照合

基準は2026年12月1日に公開されていたUKADOCと、同日の公式配布版 SSP 2.9.41。SHIORIのワイヤ基準は3.0、イベント表は3.0とSSP拡張3.1を含む。Ourinには従来のSHIORI 2.xを変換する経路もある。[UKADOCトップ](https://ukatech.shillest.net/ukadoc-spec/) · [SHIORI/3.0](https://ukatech.shillest.net/ukadoc-spec/spec_shiori3.html) · [SHIORIイベント](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html) · [SSP公式配布](https://ssp.shillest.net/)

## 桜スクリプトとSHIORIイベント

| 対象 | 確認結果 | 検証入口 |
|---|---|---|
| `\pN`・`\sN`・`\bN`・`\wN` | 括弧なしのASCII数字を1桁だけ消費する。`\w10` は50ms待って `0` を表示する。括弧付きの複数桁とOurin拡張の `\w[n]` は維持する。 | `SakuraScriptEngineTests.numericShorthandsPreserveFollowingText`・`GhostUtilityCommandTests.shortWaitPreservesFollowingDigitAndBracketedWaitConsidersBothDigits`。[UKADOCの待機タグ](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#w) |
| `alignmenttodesktop,osuwari` | SSP 2.9.33で導入されたウィンドウ追尾。Ourinの整列処理は画面端、自由配置、既定への復帰を扱う。追尾対象とオプションの処理は未実装。 | [Ourinの分岐](../Ourin/Ghost/GhostManager.swift) · [UKADOCのウィンドウ追尾](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#bang-set-alignmenttodesktop.note) |
| `--spectrum-skipbusy`、`OnSoundSpectrum` | スペクトラム通知と、再生中の通知を間引く指定は未実装。 | [音声オプション解析](../Ourin/Ghost/VideoPlayerWindow.swift) · [UKADOCのイベント仕様](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundSpectrum) |
| `textareabox` | 複数行入力と開閉、SHIORI通知を実装済み。バルーン背景に入力欄を配置する描画、`validrect`とフォント等の再現は未実装。 | `ScriptBoxPropertyTests` · [UKADOCの入力欄仕様](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#bang-open-textareabox-ID) |

構文とコマンド分岐の広い検査は `SakuraScriptDocumentationCoverageTests`、イベントの番号とReferenceは `EventReferenceTableTests`、実際の要求・応答は `ShioriRuntimeTests`、`ShioriWireCodecCompatTests`、`ShioriLoaderTests` が入口。全仕様項目の逐次再生、Windows SSPとの描画・タイミングの突き合わせは未確認。

## 現行ブランチで対応を記録している栞

内蔵は3経路、実行用の追加パッケージは17種。実行用パッケージの共通統合テスト `ShioriEnginePluginTests.installedRealEngineUsesProductionFactoryWithoutGhostConfiguration` は、各パッケージを一時プロファイルへ導入し、通常Factoryでの選択、辞書ロード、要求、終了、再ロードを確認する。17種の生成物が揃わなければこのテストはスキップする。表は再検証の入口を示し、配布ゴースト全体の合格判定は各テストが使う実データまでに限る。[既存の対応マトリクス](SHIORI_RUNTIME_COMPATIBILITY_MATRIX_ja-jp.md) · [追加パッケージの範囲](SHIORI_ENGINE_PLUGINS_ja-jp.md)

| 経路 | 既存の試験スイート | 未確認または制限 |
|---|---|---|
| 内蔵 `yaya_core` | `YayaEmily4RegressionTests`、`HistoricalYayaPropertyTests` | Emily4は `OURIN_EMILY4_DIR` が必要。上流の保存形式全般、任意SAORIは別途確認。 |
| 内蔵 里々 Mc172-3 | `ShioriRuntimeTests`、`HiroSatoriEngineTests` | 実配布Hiroの試験は `OURIN_HIRO_NAR` が必要。任意の里々辞書・SAORIは別途確認。 |
| 内蔵 KAGARI（固定上流、Lua 5.4.4） | `KagariEngineTests` | NAR固有のネイティブLua拡張は個別対応。 |
| 公式YAYA Tc607-2、AYA5互換 | `YayaEngineTests`、共通統合テスト | AYA5互換はYAYAによる。AYA1〜4や原本AYA5の全機能は未確認。 |
| 華和梨、Aosora、なし栞 | `KawariEngineTests`、`AosoraEngineTests`、`NashiEngineTests`、共通統合テスト | 各エンジンの全第三者ゴースト、外部モジュールと最低OSでの動作は別途確認。 |
| aktk、dktrtk、krht | `AktkEngineTests`、`DktrtkEngineTests`、`KrhtEngineTests`、共通統合テスト | 配布スクリプトと追加言語依存の全組合せは未確認。 |
| emo-rs、emo-rs-lua54 | `EmoRustEngineTests`、共通統合テスト | LuaJIT版は明示割当。配布NARのLua拡張は個別確認。 |
| D.N.Proxy、Kanahebi、Rosalind | `DnProxyEngineTests`、`KanahebiEngineTests`、`RosalindEngineTests`、共通統合テスト | ローカル生成のarm64ランタイムはmacOS 26以降。Windows固有の.NETライブラリを使うゴーストは個別確認。 |
| MiyoJS、SanaJK、Sana、phiori | `MiyoJSEngineTests`、`ShiolinkRealEngineTests`、`PhioriEngineTests`、共通統合テスト | SanaJK・Sanaの個別試験には指定済みのnpm・gem環境が必要。各パッケージのOS要件とゴースト独自の依存を確認する。 |
| Native、SHIORI 2.x変換、汎用SHIOLINK | `NativeShioriABITests`、`ShioriLoaderTests`、`ShioriRuntimeTests` | macOS用モジュールまたはSHIOLINK用実行ファイルが必要。Windows専用DLLの個別実装は移植または互換経路が必要。 |
| 開発サンプル cshiori、shioridll-nim、shiorigo、csaori、lib_skeleton | `CshioriEngineTests`、`NimShioriEngineTests`、`GoShioriEngineTests`、`CsaoriEngineTests`、`LibSkeletonEngineTests` | サンプル用の5種。コンパイル済みの任意のWindowsゴーストを代替する共通ランタイムは未実装。 |

公開マトリクスに別途記録された灯・ese-shiori・偽栞・忍・翡翠・結奈・美坂は、`master` の互換実装をarm64とx86_64の両方でビルドし、arm64のアプリ経路で自作辞書を使って検証した。旧Windows実装と全機能を比較した結果はない。`tkytk` は作業ブランチ・`master` ともに未対応。作者のソースと旧配布一覧は確認したが、公式サンプルNARとtkytk固有の移植・再配布条件は確認できていない。[SSP公式開発リンク](https://ssp.shillest.net/ukadoc/ssphelp/dev-links.html) · [tkytk作者ソース](https://github.com/kinokon/tkytk/tree/898c887020d472ca09bfbfc0ec1d4328a9721bbf)

Ourin独自の `shiori.macos` 指定は、通常起動と再読み込みのどちらでもゴースト内のmacOSモジュールを選ぶ。実モジュールをXPC経由で読み込み、同じ要求が再読み込み後も通ることを検証した。

NARの読み取り、展開、インストール、栞の選択、起動時の応答、表示と保存・再ロードはそれぞれ異なる検証点。アーカイブを開けても、Windows専用の栞・SAORIや素材の追加依存があれば、そのNARを動作確認済みとは記録できない。

## このMacのダウンロード済みNAR

- `Downloads` の4ファイルは、SHA-256で重複を除くと3種類。通常の `NarInstaller` で全3種類を一時領域に設置し、元ファイルのSHA-256が変わらないことを確認した。実ファイルの検証入口は `DownloadedNarCompatibilityTests`。
- 同じソースからビルドしたYAYA・里々のヘルパーをOSで隔離して、3種類の `load`、`OnFirstBoot`、`OnBoot`、`OnClose` を検証した。YAYAの辞書は6/6件と26/26件を読み込み、3種類とも各イベントが200と非空の桜スクリプトを返した。Windows専用SAORIの呼び出し、桜スクリプトの画面再生は未確認。
- 実データで見つかったYAYAの差は、入れ子の辞書読み込み順、`#` コメント、`switch` の内側ブロックにあるループと `break` 直前の出力。`switch` では `--` で区切った各出力領域から同じ位置の候補を選び、内側のブロックを1候補として扱う。構成とVMの両方に回帰テストを追加した。[YAYAの制御構文](https://yaya-shiori.github.io/yaya-docs/grammar/#07-flow-control-switch-%E6%A7%8B%E6%96%87)

## 公開マトリクスの実配布ゴースト

公開マトリクスに直接載る5作品と、個別の関連資料に載る4作品を対象にした。macOS arm64で、元の配布物から作った一時コピーを使った。栞の試験は、作業領域外への読み書き・子プロセス作成・外部ネットワーク接続を拒否するOSの隔離内で行った。里珠のTCP試験ではOurinが割り当てる単一のローカルポートだけを許可した。表示テストは、その応答から描画に使うタグを取り出し、Ourinの実ウィンドウに再生する。選択肢はラベルを保持し、元の選択先と参照を除く。9作品の15応答でキャラクターとバルーンが画面上に現れ、本文や選択肢の描画で画素が変わることを検証した。[公開マトリクス](https://furinlab.com/ourin/docs/library/shiori-runtime-compatibility-matrix/ja/)

| ゴースト | 栞の確認結果 | Ourinの表示と残件 |
|---|---|---|
| Emily4 | 内蔵YAYAで33辞書をロード。初回・通常起動、ダブルクリック、会話、終了の応答を確認。 | 起動・メニューのキャラクター窓とバルーンを確認。 |
| 9-1（Ｒポストと狛犬） | 里々で初回・通常起動、ダブルクリック、会話、終了の応答を確認。 | 起動・メニューを表示。Windows専用 `fill_desktop.dll` の画面効果は未確認。 |
| LOBO 1.0.0 | 華和梨で起動・ダブルクリック・終了、別プロセスで再ロード。 | 起動時のキャラクター窓とバルーンを確認。 [配布NAR](https://github.com/Okuajub/pcPets/blob/508f130e/Ukagakas/LOBO/LOBO_1.0.0.nar) |
| もす | KAGARIで起動・ダブルクリック・終了、別プロセスで再ロード。macOS版 `choice` を使った選択応答も確認。 | 起動時のキャラクター窓とバルーンを確認。 [作者配布](https://tatakinov.github.io/mosu/) |
| MiyoPreview | ゴースト同梱フィルターの探索を修正。実NARで初回・通常起動、ダブルクリック、終了、保存・再ロードを確認。 | 起動時のキャラクター窓と選択肢付きバルーンを確認。 [作者配布の保存版](https://web.archive.org/web/20220607205243id_/https://narazaka.net/c/ukagaka/ghost/net.narazaka.miyopreview/net.narazaka.miyopreview.nar) |
| doll_at_the_bay_window v1.0.0 | Aosoraの最上位スクリプトの初期化を修正。起動・ダブルクリック・終了・再ロード時の応答は200で、`ErrorLevel` は返らなくなった。 | 起動時のキャラクター窓とバルーン、メニュー3項目を表示。 [作者配布](https://github.com/tukinami/doll_at_the_bay_window/releases/tag/v1.0.0) |
| mancala-board-ghost v1.0.1 | Aosoraで起動・終了、ユーザー対CPUの8手と終局、対局記録の再読込を確認。 | 起動時の盤面とバルーンを表示。盤面をGUIから操作する検証は未実施。 [作者配布](https://github.com/lost-nd-xxx/mancala-board-ghost/releases/tag/v1.0.1) |
| なゆきテンプレート 2.17 | `master` の里珠TCPアダプターと隔離した同梱Perlで、初回・通常起動、本体ダブルクリック、終了、アンロード、別プロセスでの再ロードを確認。 | 起動・メニューのキャラクター窓とバルーンを確認。TCPと画面は別の試験。 [作者配布の保存版](https://web.archive.org/web/20060728102655id_/http://temp.nayuki.sherry.jp/Nayuki_217.nar) |
| Taromati2 | 公式AYA5互換エンジンは辞書のロードで異常終了。隔離した `master` のYAYA互換VMとSQLite 2の試作で77辞書を読み、初回・通常起動、会話、終了、詩の取得と作者一覧78人を確認。製品の `debeso` 対応は未実装。 | 試作が返した初回起動・自動会話・詩の各応答でキャラクター窓とバルーンを表示。 [作者配布](https://github.com/Taromati2/package-factory/releases/tag/42335781701) |

表示テストの入口は `OurinTests/RealGhostDisplayTests`。OSで隔離して得た栞応答のUTF-8ファイルを用意する。作業ディレクトリ内のJSONに `ghostRoot`、`scriptPath`、`outputDirectory`、`eventID` を指定し、`TEST_RUNNER_OURIN_REAL_GHOST_DISPLAY_CASE` と使い捨て領域を指す `TEST_RUNNER_OURIN_TEST_BASE_DIR` を付けてXcodeから実行する。1件または配列を指定できる。PNGと `display.json` には配布物の内容が含まれるため、検証機上に保存する。
