# 2026-12-01〜02 の互換性照合

基準は2026年12月2日に照合したUKADOC原稿 `0da4c37` と公式配布版 SSP 2.9.41。SHIORIのワイヤ基準は3.0、イベント表は3.0とSSP拡張3.1を含む。Ourinには従来のSHIORI 2.xを変換する経路もある。[UKADOC原稿](https://github.com/ukatech/ukadoc-spec/tree/0da4c371c987d0a35bd7393adc6bef00c1a6dcf3) · [SHIORI/3.0](https://github.com/ukatech/ukadoc-spec/tree/0da4c371c987d0a35bd7393adc6bef00c1a6dcf3/spec/shiori3) · [SHIORIイベント](https://github.com/ukatech/ukadoc-spec/tree/0da4c371c987d0a35bd7393adc6bef00c1a6dcf3/list/shiori-event) · [SSP公式配布](https://ssp.shillest.net/)

## 桜スクリプトとSHIORIイベント

| 対象 | 確認結果 | 検証入口 |
|---|---|---|
| `\pN`・`\sN`・`\bN`・`\wN` | 括弧なしのASCII数字を1桁だけ消費する。`\w10` は50ms待って `0` を表示する。括弧付きの複数桁とOurin拡張の `\w[n]` は維持する。 | `SakuraScriptEngineTests.numericShorthandsPreserveFollowingText`・`GhostUtilityCommandTests.shortWaitPreservesFollowingDigitAndBracketedWaitConsidersBothDigits`。[UKADOCの待機タグ](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#w) |
| `\![embedrestart,イベント,r0,...]`（SSP 2.9.43） | 応答が返された場合は残りのスクリプトを捨て、その応答を先頭から続けて実行する。`\__w` の基準時刻は引き継ぎ、`\__w[clear]` で取り直す。応答が返されなかった場合は `\![embed]` と同じく、タグの次から続ける。 | `EmbedRestartTests` |
| 出してすぐ消す上書きアニメーション（SSP 2.9.42 相当の高速化） | `interval,never`・オプションなしで「`overlay` を待ち0で出し、`-1` で消す」2パターンだけの定義は、スコープごとの1枚のビットマップへ直接合成する。重なりはアニメーションIDの大きい方が上。この経路は `OnAnimationFinished` を送らず、`animation.num` にも数えない。`\![anim,offset]` を指定したIDと、条件に合わない定義は従来の経路で動く。 | `SerikoStampTests` |
| `OnShellChanging`・`OnShellChanged` | UKADOCどおりGETで送り、応答スクリプトを再生する。`OnShellChanged` は Reference0=現在のシェル名、Reference1=ゴースト名、Reference2=シェルのパス。`OnShellChanging` は Reference0=切り替わるシェル名、Reference1=切り替わる前のシェル名、Reference2=切り替わるシェルのパスで、`--option=raise-event` 指定時だけ送る。`OnShellChanging` の応答は切り替え前の語りとしては再生せず、`OnShellChanged` に応答が無いときだけ再生する。 | `ShellSwitchCompatibilityTests.shellChangeReferencesFollowUkadoc`、SSP_DOOM の実起動 |
| 起動時の通知の順序 | `hwnd`・`uniqueid`・`basewareversion`・`capability`・`OnNotifySelfInfo` などの起動時通知を、`OnBoot`（`OnFirstBoot`・`OnGhostChanged`）より前に送る。起動スクリプトで窓ができた後に `hwnd` だけ送り直す。 | SSP_DOOM の実起動（詳細ログで順序を確認） |
| `\![change,ghost,自分の名前]` | 自分自身への切り替えも行う。`--option=raise-event` 指定時に `OnGhostChanging` を送り、SHIORIをunloadして読み込み直し、`OnGhostChanged`（応答なしなら `OnBoot`）を送る。`OnGhostChanging` の応答は再生しない。 | SSP_DOOM の実起動（方式の切り替え） |
| `\sN` の画像の選び方 | どのスコープでも番号どおりの `surfaceN.png`（4・3・2桁のゼロ埋めを含む）を先に探す。スコープ1の `surface1N.png` は、番号どおりの画像が無いときだけ試す。 | `ShellSwitchCompatibilityTests.surfaceNumberWinsOverTheScopeOnePrefix` |
| `currentghost.scope(ID).rect` | 実行中の窓の矩形を「左,上,右,下」で返す。主画面の左上が原点の下向き座標。 | `ShellSwitchCompatibilityTests.scopeRectIsLeftTopRightBottomFromTheTopLeft` |
| `OnKeyPress` | UKADOCどおり Reference0=キートップの文字、Reference1=Win32仮想キーコード、Reference2=押しっぱなしカウント、Reference3=窓ID、Reference4=修飾キー（`shift,ctrl,alt` のカンマ区切り）。Reference0 は UKADOC「キー名一覧」の名前（`return`・`escape`・`back`・`delete`・`home`・`pageup`・矢印・`f1`〜`f20`・`kana` など、英字は小文字、記号は日本語配列のキートップ）で、名前の無いキーは仮想キーコードの数値。記号キーは JIS 配列のキーボードなら日本語配列の Windows と同じ仮想キーコードに、それ以外は US 配列の位置で対応させる。修飾キーだけを押したとき（UKADOC の `shift`・`control`・`alt`）は未対応で送らない。`OnKeyDown`・`OnKeyUp` は従来どおり。 | `SspKeyMappingTests` |
| `OnInitialize` | 新しくロードした対象の栞に、起動のGETより前にNOTIFYを一度送る。再読込は旧栞の `OnDestroy` と新栞の `OnInitialize` の `Reference0` に `reload` を渡す。キャッシュからの復帰時は `OnCacheRestore` を使う。 | `GhostShioriLifecycleTests` の合成SHIOLINKで起動、再読込、キャッシュ復帰の要求順と宛先を照合。 [UKADOCの初期化通知](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInitialize) |
| `alignmenttodesktop,osuwari` | 桜スクリプトとゴースト・シェルの `descript.txt` からウィンドウを追尾できる。公式の座標例、ドラッグ比率、実ウィンドウの移動・前後関係を確認した。別プロセスへの追尾は `#` のウィンドウ番号と、macOSがタイトルを公開した状態での `@タイトル` を確認した。別プロセスを前面にした `active` の実測、内蔵SAORI、SSPのウィンドウモードへの連携は残る。 | `OsuwariTests`、`SerikoParserTests`、`scripts/prove_invariants.smt2`。[UKADOCのウィンドウ追尾](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#bang-set-alignmenttodesktop.note) |
| `--spectrum-skipbusy`、`OnSoundSpectrum` | 音声とローカル動画の再生位置・スペクトラムを所有ゴーストにGETで送る。再生音量を測定へ反映し、指定時は再生中と再生待ちの周期通知を間引く。開始と停止のゼロ通知は届き、先頭が `\C` の応答は再生待ちに加える。EQによる波形の加工、取得できないストリームの波形は未対応。 | `SoundSpectrumEngineTests`、`SoundPlayerTests`、生成したWAV・MP4からの波形取得。 [UKADOCのイベント仕様](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundSpectrum) · [SSP 2.9.33](https://changelog.de10.moe/entry/2026/11/08/210619) |
| `textareabox` | 複数行入力、開閉、SHIORI通知を実装した。`balloonc5` または指定された入力用画像の上に入力欄を置く。その画像が無い場合は、発話スコープで現在使うバルーンの `validrect` に、本文のフォント・文字色で横書きする。操作ボタンにはAppKit標準の表示を使う。 | `ScriptBoxPropertyTests` で入力領域、改行、フォント、背景の描画画素、決定・キャンセル時のイベントを照合。 [UKADOCの入力欄仕様](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#bang-open-textareabox-ID) |
| 名前付き `\![anim,offset]` | `animation*.name` を参照し、再生終了後のレイヤーにも絶対オフセットを適用する。移動先も `shared-index` を指定する場合は、サーフェス切り替え後の描画にオフセットを引き継ぐ。 | `SerikoParserTests`、`SerikoExecutorTests`、Mancalaの実画面操作。 [UKADOCのシェル仕様](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/) |
| `\f` の文字装飾 | 色、フォント、装飾は指定以降の文字に適用する。文字の削除後も残った文字の装飾を保持する。文字範囲単位の影と縁取りはmacOS 15以降。 | `FontCommandExecutionTests`、Z3によるUTF-16位置の検証、卓上誘技のカードの実画面。 [UKADOCの文字色](https://github.com/ukatech/ukadoc-spec/blob/main/list/sakura-script/font/f-color.md) |
| `bind` の当たり判定 | 静的に表示された着せ替えの当たり判定をクリックとSSTPの `GetCollision` が参照する。 | `DressupBindTests`、盤上の隅っこでのオセロ盤。 [UKADOCの当たり判定](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/) |

追加キャラクターは、左隣の既定位置が画面外になる場合に可視領域内へ置く。一時的な非表示では窓の大きさと原点を維持する。`GhostWindowClampTests` と `GhostUtilityCommandTests` で回帰を確認する。[UKADOCの位置指定](https://ukatech.shillest.net/ukadoc-spec/descript/ghost/#char-defaultleftx)

`\_l` は後続の文字を指定座標に描き、範囲選択肢 `\__q` の位置指定を保持する。よみびとみならいの実応答で、川柳とメニューの縦配置を確認した。`\c[line]` では座標の指定も行の区切りとして扱う。[UKADOCの描画位置](https://github.com/ukatech/ukadoc-spec/blob/main/list/sakura-script/balloon-text/_l-x-y.md) · [範囲選択肢](https://github.com/ukatech/ukadoc-spec/blob/main/list/sakura-script/choice/__q-ID.md)

構文とコマンド分岐の広い検査は `SakuraScriptDocumentationCoverageTests`、イベントの番号とReferenceは `EventReferenceTableTests`、実際の要求・応答は `ShioriRuntimeTests`、`ShioriWireCodecCompatTests`、`ShioriLoaderTests` が入口。全仕様項目の逐次再生、Windows SSPとの描画・タイミングの突き合わせは未確認。

サーフェス切替は画像とアニメーション定義を反映してから次のタグへ進む。即時表示の指定では本文をまとめて追加し、明示されたウェイトを実行する。[UKADOCのサーフェス切替と待機](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/)

Apple M2 Maxのarm64 Releaseで、翻訳済みの台本を受けてから、2体のサーフェス切替と日本語35文字の再生を終え、2つのAppKitバルーンを画像化するまでを測定した。修正前は `18f48c6`。同じPNG・台本で各1回予熱した。

| 台本 | 回数 | 修正前の中央値 | 修正後の中央値 |
|---|---:|---:|---:|
| 既定の文字送りと `\w6\_w[250]` | 3 | 4,264.6 ms | 4,203.5 ms |
| 文字送り0、明示ウェイトなし | 7 | 221.4 ms | 68.5 ms |

上段の台本は `\w6` で300 ms、`\_w[250]` で250 ms待つ。描画や文字送りにかかる時間をゼロとしても550 msを要するため、修正前の4,264.6 msに対する再生全体の速度向上は最大7.75倍。この条件で100倍にすると、作者指定の待ち時間を満たせない。 [UKADOCの通常ウェイト](https://github.com/ukatech/ukadoc-spec/tree/0da4c371c987d0a35bd7393adc6bef00c1a6dcf3/list/sakura-script/wait/w.md) · [精密ウェイト](https://github.com/ukatech/ukadoc-spec/tree/0da4c371c987d0a35bd7393adc6bef00c1a6dcf3/list/sakura-script/wait/_w.md)

## 現行ブランチで対応を記録している栞

内蔵のYAYA・里々・KAGARIに加え、里珠のランチャーと独立移植7種を同梱する。`ShioriEnginePluginTests.installedRealEngineUsesProductionFactoryWithoutGhostConfiguration` では実行用の追加パッケージ21種を一時プロファイルへ導入し、通常のFactoryで辞書ロード、要求、終了、再ロードを確認した。原本文5.8はゴースト単位で割り当てる。[既存の対応マトリクス](SHIORI_RUNTIME_COMPATIBILITY_MATRIX_ja-jp.md) · [追加パッケージの範囲](SHIORI_ENGINE_PLUGINS_ja-jp.md)

| 経路 | 既存の試験スイート | 未確認または制限 |
|---|---|---|
| 内蔵 `yaya_core` | `YayaEmily4RegressionTests`、`HistoricalYayaPropertyTests` | 引数なしの保存・復元、`STRFORM` の `$04d` 書式、64ビットの単項マイナスを確認した。公式の平文・`.ays` 保存をUTF-8とCP932で相互に読み書きできる。新規セーブは公式形式で作成する。既存の公式セーブは更新前のバイトを `.ourin-original` に保全し、同じ場所にある旧Ourin形式も読み書きする。独自DLL名・`basepath` ではDLL側に既定セーブを作り、従来の辞書側にしかない保存を原本を保持して移行する。インクルード内の保存設定は記述順に適用する。文字列以外の連想キーを含むファイルは更新を中止する。変数ごとの区切り文字は、保存の復元と更新のほか、添字・範囲・ループ・要素数で公式版と照合した。保存されたコールバックの実行と任意SAORIには未確認範囲がある。 [公式YAYAの保存実装](https://github.com/YAYA-shiori/yaya-shiori/blob/ab03004cfc8cb1a6b871c485a5b1ef746ae81ba5/basis.cpp#L1557) |
| 内蔵 里々 Mc172-3 | `ShioriRuntimeTests`、`HiroSatoriEngineTests` | 実配布Hiroの試験は `OURIN_HIRO_NAR` が必要。任意の里々辞書・SAORIは別途確認。 |
| 内蔵 KAGARI（固定上流、Lua 5.4.4） | `KagariEngineTests`、`engines/kagari/tests/test_native_modules.py` | 同名のmacOS版がなければ、実NARのBudouX、Word2Vec、OSDetect、Connect6、Cocoa、Sharo、Charlotte、Kay、TexasHoldemUtil、MahjongUtilCustomの `shanten_normal` を組み込みで実行する。追加SAORIは個別対応。 |
| 灯、ese-shiori、偽栞、忍、翡翠、結奈、美坂 | `AdditionalShioriEngineTests`、`MisakaEngineTests` | 固定MITソースからarm64/x86_64を生成し、arm64の通常FactoryとXPCで保存・再ロードを検証。旧Windows実装の全構文・保存形式、同時起動の制約は追加検証が必要。 [移植の固定ソース](https://github.com/opera7133/utatane-modules/tree/d0cc4cfa3d06aade166363d3864b56e750852328) |
| 里珠 | `RishuProxyTests` | 元の `rishu_remote.pl` を作業コピーから実行。ゴースト内と割当済みループバック接続をOSで隔離。実行先とビルド時のシステムPerl ABIに互換性が必要。 [ランチャーと検証手順](../engines/rishu/README.md) |
| tkytk | `engines/tkytk/test_host.py`、共通統合テスト | Lua 5.2.3に旧配布物の `reqparse` と文字コード変換を組み込み、arm64とRosetta 2のx86_64で検証。作者の2013年サンプルは `load` が値を返さずロードに失敗する。 [作者ソース](https://github.com/kinokon/tkytk/tree/898c887020d472ca09bfbfc0ec1d4328a9721bbf) |
| 公式YAYA Tc608-8、AYA5互換 | `YayaEngineTests`、共通統合テスト | 公式POSIX試験はarm64とRosetta 2で各144項目。`FREADJSONL` とJSONキー抽出を合成辞書で確認。 [公式リリース](https://github.com/YAYA-shiori/yaya-shiori/releases/tag/Tc608-8) |
| 文5.8.0.240（作者原本） | `engines/aya5-original/test_original.py`、共通統合テスト | 1ゴースト1子プロセス。CP932の往復、2体同時起動時の状態分離、途中EOFからの保存を確認。AYA1〜4とWindows専用SAORIは別途確認。 [作者配布](http://umeici.onjn.jp/files/aya5_240.zip) |
| Pasta v0.6.5 | `engines/pasta/test_shiolink.py`、共通統合テスト | 公式RustソースのSHIORI 3 ABIを使用。arm64とRosetta 2で通信、辞書とプロファイルの隔離、入れ子のモジュール配置を確認。SHIORI 4 ABIとSHIORI 2.xは対応していない。 [公式リリース](https://github.com/ekicyou/pasta/releases/tag/v0.6.5) |
| Minato v0.5.0 | `engines/minato/build.py --check`、共通統合テスト | 公式プレリリースのパーサーとVMを静的リンク。arm64とRosetta 2で通信、保存、入れ子のモジュール配置、Seatbeltによる隔離を確認。Win32 SAORIのロードと直接SSTPの `get_property` は利用できない。 [公式リリース](https://github.com/mizuki-yura/minato/releases/tag/v0.5.0) |
| 華和梨、Aosora、なし栞 | `KawariEngineTests`、`AosoraEngineTests`、`NashiEngineTests`、共通統合テスト | 各エンジンの全第三者ゴースト、外部モジュールと最低OSでの動作は別途確認。 |
| aktk、dktrtk、krht | `AktkEngineTests`、`DktrtkEngineTests`、`KrhtEngineTests`、共通統合テスト | 配布スクリプトと追加言語依存の全組合せは未確認。 |
| emo-rs、emo-rs-lua54 | `EmoRustEngineTests`、共通統合テスト | LuaJIT版は明示割当。配布NARのLua拡張は個別確認。 |
| D.N.Proxy、Kanahebi、Rosalind | `DnProxyEngineTests`、`KanahebiEngineTests`、`RosalindEngineTests`、共通統合テスト | ローカル生成のarm64ランタイムはmacOS 26以降。Windows固有の.NETライブラリを使うゴーストは個別確認。 |
| MiyoJS、SanaJK、Sana、phiori | `MiyoJSEngineTests`、`ShiolinkRealEngineTests`、`PhioriEngineTests`、共通統合テスト | SanaJK・Sanaの個別試験には指定済みのnpm・gem環境が必要。各パッケージのOS要件とゴースト独自の依存を確認する。 |
| Native、SHIORI 2.x変換、汎用SHIOLINK | `NativeShioriABITests`、`ShioriLoaderTests`、`ShioriRuntimeTests` | macOS用モジュールまたはSHIOLINK用実行ファイルが必要。Windows専用DLLの個別実装は移植または互換経路が必要。 |
| 開発サンプル cshiori、shioridll-nim、shiorigo、csaori、lib_skeleton | `CshioriEngineTests`、`NimShioriEngineTests`、`GoShioriEngineTests`、`CsaoriEngineTests`、`LibSkeletonEngineTests` | サンプル用の5種。コンパイル済みの任意のWindowsゴーストを代替する共通ランタイムは未実装。 |

Ourin独自の `shiori.macos` 指定は、通常起動と再読み込みのどちらでもゴースト内のmacOSモジュールを選ぶ。実モジュールをXPC経由で読み込み、同じ要求が再読み込み後も通ることを検証した。

NARの読み取り、展開、インストール、栞の選択、起動時の応答、表示と保存・再ロードはそれぞれ異なる検証点。アーカイブを開けても、Windows専用の栞・SAORIや素材の追加依存があれば、そのNARを動作確認済みとは記録できない。

通常のインストーラーで公式Pasta NARとMinato ZIPを一時領域へ導入した。Minato ZIPのように単一の梱包フォルダ直下に `install.txt` がある場合は、そのフォルダをパッケージのルートとして扱う。栞の指定とアーカイブのSHA-256を確認した。

## このMacのダウンロード済みNAR

- `Downloads` の4ファイルは、SHA-256で重複を除くと3種類。通常の `NarInstaller` で全3種類を一時領域に設置し、元ファイルのSHA-256が変わらないことを確認した。実ファイルの検証入口は `DownloadedNarCompatibilityTests`。
- 同じソースからビルドしたYAYA・里々のヘルパーをOSで隔離して、3種類の `load`、`OnFirstBoot`、`OnBoot`、`OnClose` を検証した。YAYAは梵鐘の6辞書と、サブフォルダを含むAdaptationの35辞書を読み込んだ。実応答を使った12ケースをOurinの実ウィンドウで再生し、初回と通常起動、ダブルクリックメニュー、対応する終了・説明画面を確認した。
- 篠澤さんのメニューはWindows区切りを含むパスからインラインPNG4枚を読み込み、各画像の描画画素を確認した。14項目を保持し、実バルーンの縦スクロールで末尾「ありがとう」まで表示した。相方のバルーンに指定された6つの空行も確認した。各作品のWindows専用SAORIや全選択肢の実行結果は未確認。
- 実データで見つかったYAYAの差は、入れ子の辞書読み込み順、`#` コメント、`switch` の内側ブロックにあるループと `break` 直前の出力。`switch` では `--` で区切った各出力領域から同じ位置の候補を選び、内側のブロックを1候補として扱う。構成とVMの両方に回帰テストを追加した。[YAYAの制御構文](https://yaya-shiori.github.io/yaya-docs/grammar/#07-flow-control-switch-%E6%A7%8B%E6%96%87)

## 公開マトリクスの実配布ゴースト

公開マトリクスと関連資料に載る実配布物19作品を、macOS arm64で元の配布物から作った一時コピーを使って検証した。栞の試験は、作業領域外への読み書き・子プロセス作成・外部ネットワーク接続を拒否するOSの隔離内で行った。里珠にはテストが割り当てる単一のローカルポートを許可した。表示試験では実応答を使った90ケースで、描画と選択肢のラベルをOurinの実ウィンドウで確認した。盤面の表示には連続する応答も組み合わせた。選択肢の送信先と参照は試験用に置き換え、盤面の `bind` は通知なしで再生した。[公開マトリクス](https://furinlab.com/ourin/docs/library/shiori-runtime-compatibility-matrix/ja/)

| ゴースト | 栞の確認結果 | Ourinの表示と残件 |
|---|---|---|
| Emily/Phase4.5 | 作者の現行NARから内蔵YAYAで33辞書をロード。初回・通常起動、ダブルクリック、会話と終了を確認し、別プロセスで起動回数が1から2に引き継がれた。公式YAYAで41回まで記録した平文・暗号化セーブも、それぞれOurinで42回、43回と更新し、各回の保存を別プロセスの公式YAYAで再読込した。新規セーブも公式YAYAで1回、2回と読み戻せた。日本語の名前・配列と初回更新前の元バイトも照合した。 | 通常のNARインストーラで同梱バルーンも導入し、起動・会話・メニュー・終了を表示した。現行・旧版のメニュー3件で日付の展開と、チェック画像9個・閉じるボタンの描画画素を確認した。公式セーブを引き継いだ4起動でも、起動・メニュー・終了の計12画面を照合した。 [作者配布](https://sspnormal.shillest.net/ghost.html) |
| 9-1（Ｒポストと狛犬） | 里々で初回・通常起動、ダブルクリック、会話、終了の応答を確認。 `fill_desktop.dll` の赤・青・黄・リセットをmacOS向けに実装。 | 起動・メニューを表示。実辞書から一時デスクトップ窓の3色とリセットを確認。外部由来の要求でも直前の色を保持した。 |
| LOBO 1.0.0 | 華和梨で起動・ダブルクリック・終了、別プロセスで再ロード。 | 起動時のキャラクター窓とバルーンを確認。 [配布NAR](https://github.com/Okuajub/pcPets/blob/508f130e/Ukagakas/LOBO/LOBO_1.0.0.nar) |
| もす | KAGARIで起動・ダブルクリック・終了、別プロセスで再ロード。macOS版 `choice` を使った選択応答も確認。 | 起動時のキャラクター窓とバルーンを確認。 [作者配布](https://tatakinov.github.io/mosu/) |
| MiyoPreview | ゴースト同梱フィルターの探索を修正。実NARで初回・通常起動、ダブルクリック、終了、保存・再ロードを確認。 | 起動時のキャラクター窓と選択肢付きバルーンを確認。 [作者配布の保存版](https://web.archive.org/web/20220607205243id_/https://narazaka.net/c/ukagaka/ghost/net.narazaka.miyopreview/net.narazaka.miyopreview.nar) |
| doll_at_the_bay_window v1.0.0 | Aosoraの最上位スクリプトの初期化を修正。起動・ダブルクリック・終了・再ロード時の応答は200で、`ErrorLevel` は返らなくなった。 | 起動時のキャラクター窓とバルーン、メニュー3項目を表示。 [作者配布](https://github.com/tukinami/doll_at_the_bay_window/releases/tag/v1.0.0) |
| mancala-board-ghost v1.0.1 | Aosoraで起動・終了、ユーザー対CPUの8手と終局、対局記録の再読込を確認。 | 実ウィンドウへのダブルクリックから先手・かんたんを選択し、小穴をクリック。栞が受けた座標とコリジョン、14か所の石数、連続手番のバルーン、着手前後の盤面画像の変化を確認。 [作者配布](https://github.com/lost-nd-xxx/mancala-board-ghost/releases/tag/v1.0.1) |
| なゆきテンプレート 2.17 | 通常Factoryと同梱の里珠ランチャーで、初回・通常起動、ダブルクリック、終了、保存、別プロセスでの再ロードを確認。終了要求後に残るPerlプロセスは期限付きで回収した。 | 起動・メニューのキャラクター窓とバルーンを別のアプリ表示試験で確認。 [作者配布の保存版](https://web.archive.org/web/20060728102655id_/http://temp.nayuki.sherry.jp/Nayuki_217.nar) |
| Taromati2 | 隔離した内蔵YAYAとアプリ同梱のSQLite 2ヘルパーで77辞書を読み、初回・通常起動、詩の取得と各78名の作者一覧、終了を確認。終了時に保存したデータはアクティブDBの削除後に再起動で復元した。公式AYA5互換エンジンの辞書ロードでは異常終了する。 | 実アプリ試験が返した初回起動・詩のキャラクター窓とバルーンを表示。自動会話は隔離した同じ系統のVMから取得した応答を表示。 [作者配布](https://github.com/Taromati2/package-factory/releases/tag/42335781701) |
| knowledgeable_kernel v2.0.0 | KAGARIで起動・ダブルクリック・終了と別プロセス再起動を確認。初回ログイン完了で `os_detect` を呼び、Darwinで応答を確認。 | 起動時の両キャラクター非表示と台詞、3桁ゼロ埋めサーフェス、ログイン完了のキャラクターとバルーンを表示。 [作者配布](https://github.com/Tatakinov/knowledgeable_kernel/releases/tag/v2.0.0) |
| 盤上の隅っこで 1.0.0 | Connect6は11手目で終局。オセロは既定深さ9で初手のCPU応手を確認し、深さ3で55手・強制パス7回を経て黒2対白57で終局。五目並べは黒が125手目で五連を作った。コリドールは駒と壁の着手を照合し、2人・3人・4人戦は14手・20手・30手で終局。通常ビルドでのバックギャモンは375手番で白が勝ち、881回の駒移動を独立したルール実装と照合した。麻雀は6萬を切ってリーチした後、次のツモで和了を返した。最初の打牌判断はCPU約56 ms。 | 起動、ボードゲームの着手と終局、麻雀の開始・リーチ・ツモ・終了を実ウィンドウで表示。オセロと五目並べは選択可能なマスが着手後に無効になり、コリドールは駒と壁の着手前後を画像で照合。バックギャモンは駒とダイスを表示し、白の着手前後で盤面の画素と当たり判定を照合した。拡張子のない `element` は同名のPNGを補って描画する。原版DLLのCPU応手・評価値、4人麻雀卓の実通信、チェスと将棋の外部思考エンジンは未確認。 [作者配布](https://github.com/Tatakinov/banjou_no_sumikko_de/releases/tag/1.0.0) · [Cocoa](../engines/kagari/saori/cocoa/README.md) · [Sharo](../engines/kagari/saori/sharo/README.md) · [Charlotte](../engines/kagari/saori/charlotte/README.md) · [Kay](../engines/kagari/saori/kay/README.md) · [麻雀](../engines/kagari/saori/mahjong_util/README.md) |
| よみびとみならい v1.1.0 | 実NAR同梱の4万4,872語を読み、オフラインで3句を生成。保存済みブックマークの説明文をBudouXで折り返す経路も確認。 | 起動・メニュー・終了、折り返した説明文と生成した句を表示。Windows版Word2Vecとの数値の全件照合と追加のAI解説は未確認。 [作者配布](https://github.com/Tatakinov/yomibito_minarai/releases/tag/v1.1.0) |
| 卓上誘技（desktop_tempter 1.0.0） | 「盤上の隅っこで」と隔離起動し、本番の桜スクリプト再生、`raiseother`、SSTP受信Dispatcherを通してショーダウンと配当を確認。229イベントのうちゴースト間配送は32件で、配当前後のチップ総数は4000。配送の接続には試験用リレーを使用し、実リスナーとの通信は未確認。 | 作者別配布の600×600の専用バルーンで、メニュー、ショーダウンと配当を表示。白文字と指定サイズに加え、カード4色と勝者の強調色を描画画素で確認。 [作者配布と専用バルーン](https://tatakinov.github.io/desktop_tempter/index.html) |
| 山茱萸しゃしゃぶ | 保存版の作者NARで2回のロード、起動、Head・Bustのクリック、終了を確認。`OnInitialize` は作者の辞書が `nil` を `pairs` に渡し、500を返す。起動前後と `reload` で再現した。 | 起動と両クリックのキャラクターとバルーンを表示。 [作者の旧配布一覧](https://web.archive.org/web/20140410174703/http://kinoko.pw/ukagaka/) · [Common Crawl保存索引](https://index.commoncrawl.org/CC-MAIN-2018-51-index?url=kinoko.pw%2F%2A&output=json&filter=status%3A200) |
| 紺野ややめ | 公式YAYA Tc608-6で初回・通常起動、主メニュー、会話と頻度設定の選択、終了、保存と再ロードを確認。 | 起動、主メニューと設定、終了の応答を表示。 [整備班の配布](https://ms.shillest.net/yayame.xhtml) |
| 紺野あやめ（文5.8版） | 作者原本のSHIOLINK子プロセスとdylibで、起動、頭のダブルクリック、トーク、終了時の保存を確認。 | 起動、ダブルクリック、終了の応答を表示。 [作者配布](http://umeici.onjn.jp/files/konnoayame_v5p8.nar) |
| はろー、ぱすた！ | 公式NARの作業コピー2体で製品SHIOLINKを同時起動。起動、クリック、選択、終了、再ロードを含む88応答を確認。会話回数は再起動後も各体の値を引き継いだ。 | 初回・通常起動、頭のダブルクリック、胴体の2択メニュー、プリンの選択応答、終了を実ウィンドウで表示。 [作者配布](https://github.com/ekicyou/pasta/releases/tag/v0.6.5) |
| 湊サンプルゴースト | 公式ZIPで起動、クリック、地域・都市選択、喋り間隔の変更、同梱リスト表示、終了と再起動。選んだ都市・間隔と起動回数を別プロセスで読み戻した。作者辞書は未定義キーを `notice` で返し、初回フラグは0のまま。 | 初回・通常起動、メニュー、地域選択、同梱リスト、終了などの応答を表示。 [作者配布](https://github.com/mizuki-yura/minato/releases/tag/v0.5.0) |
| スチームにしき（2012-11-14版） | 作者NARを隔離して初回・通常起動、頭・両目・顔のクリック、終了、保存の再読込を確認。 | 通常のNARインストーラで導入。CP932の入れ子のSHIORIパスと、起動・クリックのキャラクター窓とバルーンを確認した。2014-02-08更新版は未取得。 [作者配布の保存版](https://web.archive.org/web/20121115021734id_/http://wota.zbz.bz:80/tkytk.html) |

表示テストの入口は `OurinTests/RealGhostDisplayTests`。OSで隔離して得た栞応答のUTF-8ファイルを用意する。作業ディレクトリ内のJSONに `ghostRoot`、`scriptPath`、`outputDirectory`、`eventID` を指定し、`TEST_RUNNER_OURIN_REAL_GHOST_DISPLAY_CASE` と使い捨て領域を指す `TEST_RUNNER_OURIN_TEST_BASE_DIR` を付けてXcodeから実行する。1件または配列を指定できる。`ghostArchive` を指定するとNARと同梱バルーンを通常のインストーラで導入する。別配布の専用バルーンは `TEST_RUNNER_OURIN_REAL_GHOST_BALLOON_NAR` を使う。`expectedGlyphColors` と `expectedInlineImages` は文字とインライン画像の描画画素を照合し、`expectedBalloonTextPattern` はスコープ0の表示文字列を正規表現で照合する。`boardMove.hit` に領域名と座標を指定すると着手前後の当たり判定を照合する。PNGと `display.json` には配布物の内容が含まれるため、検証機上に保存する。

マンカラの実操作には [隔離ワーカー](../scripts/mancala_fixture.py) を使う。`/private/tmp/ourin-mancala-interaction.*` の新規ディレクトリへ `fixture.py` としてコピーし、`prepare --archive <公式NAR> --engine <検証済みAosora dylib>` を指定する。生成した `manifest.json` と `data` をそれぞれ `TEST_RUNNER_OURIN_MANCALA_INTERACTION_CASE` と `TEST_RUNNER_OURIN_TEST_BASE_DIR` に指定する。栞をロードする前に領域外の読み書き、実行形式ファイルの読み込み、別プロセスの実行と通信が拒否されることを検証する。

### SSP_DOOM ver1.1（伺かDOOM）

公開マトリクスの19作品とは別に、SSP 2.9.42/2.9.43 と YAYA Tc608-8 が対応した SSP_DOOM ver1.1 を、作者配布のアーカイブから隔離した作業フォルダへ展開して実アプリ（Release ビルド、arm64）で確認した。

| 項目 | 確認結果 |
|---|---|
| 起動から描画まで | 内蔵YAYAで起動し、タイル版（16色）への方式切替（自分自身への `\![change,ghost]`）、シェル切替、58スコープの配置、ゲーム画面の描画まで進む。起動からゲーム開始まで約2.9秒。 |
| 画面 | 8列×7行のタイルを、辞書が出力した同じフレームを別途描画した画像と比べて一致。ステータスバー（スコープ1の `surface5`）も表示。 |
| 速度 | 1フレーム13,440個の `\i` を57ms周期で処理。詳細ログを有効にした状態で360フレームを平均17.58fps、フレーム間隔の中央値57ms（ゴースト側の設計値）。 |
| `\![embedrestart]` | ゴーストは `basewareversion` が `ssp` の2.9.43以上のときだけ使う。Ourinは `ssp` を名乗らないため、実アプリでは従来の `\![raise]` 経路で動く。`embedrestart` 自体は単体テストで確認。 |
| 未確認 | 実キーボードからの操作、バルーン版と256色タイル版、セーブ・ロード、メニュー、音。 |
