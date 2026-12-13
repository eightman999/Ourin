# SHIORIランタイム互換性マトリクス

**更新日:** 2026-12-13
**位置付け:** SHIORIランタイム選択・ロード・障害隔離の正本。仕様語彙はUKADOC SHIORI/3.0およびghost `descript.txt`に従う。

## 状態定義

- **実装**: 通常のGhostManager起動経路へ接続済み
- **自動試験**: 実バイナリまたは注入可能なfixtureで継続検証済み
- **実ゴースト**: 配布ゴーストで起動・会話・終了を確認済み
- **隔離**: ハング/クラッシュがOurin本体へ波及しない

## 2026-12-13 開発版での追加確認

- **追加の栞 21 種**　[CPU 別の構成](SHIORI_ENGINE_PLUGINS_ja-jp.md#cpu-別の構成)を用意した。14 種は Universal 2、D.N.Proxy・Kanahebi・Rosalind はプロセスの CPU に合わせて同梱の .NET ホストを選択する。MiyoJS・SanaJK・Sana・phiori は同梱の Node.js・Ruby・Python を切り替える。
- **Crave The Grave（Haine）v1.5.3**　[専用の栞](../engines/haine/README.md)をローカルでビルドし、`haine.plugin` を導入する。起動時に `haine.dll` の SHA-256 を照合し、同じ版の Rust 実装を SHIOLINK 子プロセスで実行する。arm64 で初回トーク、保存・再起動、頭のダブルクリックと「話の続き」の選択を確認した。[試験範囲と制限](COMPATIBILITY_CURRENT_ja-jp.md)
- **里々から YAYA の SAORI を呼ぶ作品**　「ロスト・ユー・サムウェア」の単体 NAR で内蔵エンジン同士の呼び出しと、初回設定、メニュー、終了・再起動を確認。ゴーストの DLL を実行する許可は不要。詳細は[配布物ごとの確認記録](COMPATIBILITY_CURRENT_ja-jp.md)を参照。
- **Windows DLL**　別プロセスの実行部で、選択式の確認画面と、同じフォルダかその下にある同じ CPU 向けの依存 DLL を扱う。ネイティブ DLL の未バインドの RVA 形式の遅延インポートは起動時に解決する。IL 専用の .NET モジュールは一部の静的メソッドと命令に限る。明示的に許可した署名なしの補助 DLL から公開静的メソッドを直接呼ぶ例を確認した。対応する `MessageBox.Show` は専用の表示許可がある場合に限り macOS の確認画面へ渡す。各機能の明示許可と[対応する形式](../engines/windows-dll/README.md)を確認する。D.N.Proxy などの追加エンジンにはそれぞれ別の動作条件がある。

## 2026-12-02 開発版の確認

灯・ese-shiori・偽栞・忍・翡翠・結奈・美坂を通常のNative/XPC経路へ接続した。里珠は同梱ランチャーを介し、対象ゴーストと割り当て済みループバック接続に隔離してなゆきテンプレートの起動・会話・終了・再起動を確認した。公式YAYAはTc608-6に更新した（2026-12-06にTc608-8へ更新）。作者原本の文5.8.0.240、Pasta v0.6.5、Minato v0.5.0を子プロセスで実行する。arm64のアプリで21種の実行用プラグインを一時導入し、ロード、要求、終了、再ロードを確認した。[最新の版別・作品別検証記録](COMPATIBILITY_CURRENT_ja-jp.md)

KAGARIではConnect6、オセロ、五目並べ、コリドール、バックギャモンの終局と、麻雀の打牌・リーチ・ツモの応答と表示を確認した。隔離した2体のポーカーは本番の桜スクリプト再生とSSTPの配送処理を経て終局し、ショーダウンのカード4色を実ウィンドウで確認した。よみびとみならいは川柳の生成と縦配置、tkytkは作者配布の山茱萸しゃしゃぶの起動、クリック、終了と表示を確認した。[作品別の検証記録と残件](COMPATIBILITY_CURRENT_ja-jp.md#公開マトリクスの実配布ゴースト)

作者配布の現行Emily/Phase4.5とスチームにしき2012-11-14版は、OS隔離下での起動、クリック、終了、別プロセスでのデータ復元を確認した。通常のNARインストーラで導入した後、両作品のキャラクター窓とバルーンを表示し、Emilyのメニュー画像を画素で照合した。[作品別の検証記録と残件](COMPATIBILITY_CURRENT_ja-jp.md#公開マトリクスの実配布ゴースト)

## ランタイム

| 対象 | 選択規則 | 実装 | 自動試験 | 実ゴースト | 隔離 | 備考 |
|---|---|---:|---:|---:|---:|---|
| YAYA | `yaya.dll`, `libyaya.*`, `yaya_core` | 済 | 済 | Emily4回帰あり | 済 | helper障害時は終了し、次要求前にロード文脈を復元 |
| 里々 | `satori.dll`, `satoriya.dll`, `satori_core` | 済 | 実辞書＋外部SAORI fixture | `9-1`、ロスト・ユー・サムウェアで確認 | 済 | 固定版SATORIをUniversal 2 helperとして同梱 |
| 華和梨 | macOS 13 以降で `kawari.dll`、`kosui.dll`、華和梨の設定がある `shiori.dll` | 済 | 済 | ikaga の起動 | Native XPC | 追加の栞を選択していないときに同梱ライブラリで辞書を読む |
| Windows DLL（実験版） | 設定でパス・用途・ハッシュを許可した x86 / x64 の栞。既定は内蔵の栞を優先 | 済 | 実 DLL＋自作 DLL | YAYA 3 件、里々 1 件で初回・通常起動、終了と専用セーブの再読込 | 別プロセス | Wine 不要。`ourin-dll-emulator` 同梱版が対象。辞書も個別に許可し、専用保存は任意。[制限と旧 Wine 構成](../engines/windows-dll/README.md) |
| Native Bundle | その他の`*.bundle/*.plugin` | 済 | Fake loader | 未 | 既定で済 | XPC Service内でC ABIをロード。明示的inprocess設定時のみ直接ロード |
| Native Dylib | その他の`*.dll/*.dylib/*.so` | 済 | Loader単体＋embedded XPC | 未 | 既定で済 | macOSではWindows DLLを除外し、XPC Service内で代替moduleをロード |
| Native XPC | 既定。`OURIN_SHIORI_ISOLATION_MODE=inprocess`でのみ無効 | 済 | 実fixtureの別PID往復 | 未 | 済 | 接続単位session、load/request/unload、5秒watchdog |
| SHIORI 2.x | Native backendを互換ラッパーで変換 | 済 | 済 | 未 | backend依存 | `Shiori2CompatBackend`を使用 |

## 2026-10-30 開発版のSHIORIエンジンプラグイン

追加エンジンは、実行環境を含む **`.plugin`** として導入する。Finderで1項目として選択でき、ZIPの展開は不要。YAYA・里々・KAGARIの既存内蔵経路は維持する。以下は開発中の作業ツリーの結果であり、配布中のアプリへの収録状況はリリースノートで確認する。

**生成済み22パッケージは、実行用17と開発用サンプル5。** 外部公開は行っていない。通常のSHIORIエンジンと、PLUGINイベントAPI用プラグインは別に扱う。

| パッケージ | 接続・実行環境 | 今回の成果物・制限 |
|---|---|---|
| 公式YAYA Tc608-8 | Native / XPC、C longのmulti-instance ABI | Universal2・macOS13以降。導入時は`yaya.dll`を公式エンジンへ、未導入時は既存の独自互換VMへ接続 |
| AYA5互換（公式YAYA Tc608-8） | Native / XPC、`aya.dll` / `aya5.dll` | Universal2・macOS13以降。AYA5設定名探索とCP932往復。原本AYA5やAYA1〜4の実装ではない |
| なし栞 1.0.4-alpha系（macOS移植） | SHIOLINK、1ゴースト1子process | Universal2・macOS13以降。許諾済みmainの実interpreter、`ghost.json` / `nashi_save.json`。版応答1.0.0は上流のまま |
| 華和梨（KAWARI） | Native / XPC | Universal2。実エンジン、保存・再ロード。GUIで導入・割当・自動選択復帰・ダブルクリックを確認 |
| Aosora | Native / XPC、instance-ID ABI | Universal2。終了時保存のPOSIX境界を修正。ローカル個人利用用 |
| aktk / dktrtk / krht | SHIOLINK、mruby / AngelScript / Tcl同梱 | arm64。追加言語runtimeのインストール不要 |
| emo-rs / emo-rs-lua54 | Native / XPC、LuaJIT / Lua 5.4 | arm64。`emo.dll`はLua 5.4版を自動選択、LuaJIT版は明示割当 |
| D.N.Proxy / Kanahebi / Rosalind | SHIOLINK、.NETと依存同梱 | arm64、今回のBrotli依存によりmacOS 26.0以降 |
| MiyoJS / SanaJK | SHIOLINK、Node.js同梱 | arm64、macOS 13.5以降 |
| Sana / phiori | SHIOLINK、Ruby / Python同梱 | arm64、今回のruntimeはmacOS 26.0以降 |
| cshiori / shioridll-nim / shiorigo / csaori / lib_skeleton | コンパイル済み開発用サンプル | 任意のWindowsゴースト向けには自動選択しない。NimのみUniversal2、他はarm64 |

今回の関連6suiteは **46 test PASS、skip 0**。実行用17パッケージすべてで、実際の`.plugin`導入から通常Factory、要求、終了、再ロードを確認した。新3種はGUI導入と実キャラクターのダブルクリックから期待応答・スクリプト再生tokenまで確認。バルーン文字画像そのものは別途取得していない。公式YAYA上流の未改変smokeはarm64/Rosetta各110項目、なし栞上流のbehaviorは81項目が成功。Intel実機・最低OS実機・全第三者ゴースト・任意SAORIの網羅検証は未実施。

ゴースト自身のmacOSモジュールと明示的な`SHIOLINK.ourin.ini`を優先し、曖昧な自動選択は行わない。Ourin側での割当・解除は元ゴーストの辞書や`descript.txt`を書き換えない。許諾未確認のものを再配布可能とは扱わない。

導入・生成・利用条件は[SHIORIエンジンプラグイン](SHIORI_ENGINE_PLUGINS_ja-jp.md)、最新の検証は[追加3種の記録](SHIORI_ADDITIONS_2026-10-30.md)、以前の19パッケージの検証は[初期プラグイン記録](SHIORI_PLUGIN_VERIFICATION_2026-10-29.md)を参照。

## 2026-10-25 開発版での追加検証（当時の記録）

以下は初期の同梱方式とその時点の検証記録。現在の追加プラグイン方式・GUI確認は前節を参照する。

公開版 v0.0.1.21 には以下の新しい同梱エンジン・SHIOLINK拡張は含まれない。

| 対象 | 実装・配布物 | 確認済み | 残件 |
|---|---|---|---|
| 華和梨 | 固定上流をUniversal 2 dylibとして同梱、macOSモジュールの無いKAWARI辞書を解決 | 実エンジンのin-process/XPC、LOBOの起動・会話・終了・保存・別process再load | Ourin GUI上の実ゴースト操作と広い辞書網羅 |
| KAGARI | 固定上流＋Lua 5.4.4、instance-ID ABI、Universal 2同梱 | 実エンジンのin-process/XPC、最小Lua lifecycle・load失敗 | もすはmacOS版saori_universal.native不足。実ゴーストの保存・再起動は未完 |
| SHIOLINK / MiyoJS | 外部processアダプターを通常factoryへ接続、Node.jsは別途必要 | 実子process fixture、MiyoJS 2.0.3実エンジン＋最小辞書の起動・日本語/絵文字・終了 | MiyoPreview NARは配布元timeoutで未入手。実配布ゴースト・追加フィルタ・画面操作は未確認 |
| 灯 / ese-shiori / 偽栞 / 忍 / 翡翠 / 結奈 / 美坂 | MITの独立したmacOS互換実装を固定ソースからUniversal 2同梱、結奈は実験的 | 7製品のarm64/x86_64・最低OS13.0を確認。実同梱dylibのin-process/XPC/通常factory・保存再load成功。6種は別process再loadを両CPUで確認 | 全配布ゴースト・全構文・Windows保存形式の移行は未検証。同一栞の複数同時起動に制限 |
| 里珠 (Rishu/Proxy) | `rishu_proxy.dll` から隣接する `rishu_remote.pl` をPerlで起動し、loopback TCPで接続 | 公式1.1.32未改変サンプル＋実adapterでLOAD/GET/NOTIFY/UNLOAD/EXIT・日本語・子process回収 | Perlと依存モジュールは別途必要。人格ゴースト・画面操作は未確認 |
| Aosora（任意導入） | 利用者が用意したmacOSライブラリを `OURIN_AOSORA_ENGINE` で指定。通常配布へは非同梱 | 64bit instance ABI、実ライブラリのin-process/XPC/通常factory・保存再load。実配布2件の詳細は[個別記録](compatibility-corpus/aosora.md) | 会話・ゲーム・GUI全体、Intel実機、ソース由来ライブラリの再配布許諾 |

KAGARIのLuaSocket／luautf8／luachild／lua-iconvは検証用にmacOSビルドしたが、配布ゴースト固有の追加依存まで同梱したものではない。Windows DLLやLinux ELFはmacOSで直接実行しない。

資料: [追加対応の検証結果](SHIORI_EXPANSION_VERIFICATION_2026-10-25.md)、[追加栞7種](ADDITIONAL_SHIORI_ja-jp.md)、[里珠](RISHU_ja-jp.md)、[SHIOLINK/MiyoJS](SHIOLINK_ja-jp.md)、[macOSモジュール指定](NATIVE_SHIORI_ABI_ja-jp.md)。

証拠: [実ゴースト検証](REAL_GHOST_VERIFICATION_2026-10-25.md)、[もすの検証](delegation/kagari-mosu-report.md)、[エンジン導入](KAWARI_KAGARI_ENGINES_ja-jp.md)。[既知の問題](KNOWN_ISSUES_ja-jp.md)と[報告手順](BUG_REPORT_GUIDE_ja-jp.md)も参照。

## P0受け入れ条件

- [x] `GhostShioriRuntime`に`load/request/unload`とロード状態がある
- [x] 通常起動と`execute load shiori`が同じ`descript.txt`の`shiori.macos`優先・`shiori`fallback規則を使用する
- [x] load成功後だけGhostManagerとEventBridgeへruntimeを公開する
- [x] unload/reload時にEventBridgeが旧runtimeを保持しない
- [x] Native SHIORIが共通ワイヤCodec経由で構造化応答を返す
- [x] YAYA/里々のIPC timeout時にhelperを終了し、直列readタスクを残さない
- [x] Windows DLLとmacOS moduleが併存した場合にmacOS moduleを選択する
- [x] timeout後に同一runtimeがhelperを自動再生成し、ロード状態を復元する
- [x] Native SHIORIを実在するXPC Serviceへ隔離する

P0は2026-07-13に完了。強制終了直前の未保存VM変数やSAORI副作用は復元できず、最後に永続化された状態から再ロードする。

## P1受け入れ条件

- [x] `ukatech/satoriya-shiori`をtag/commit固定し、BSD-2-Clause本文とローカルpatch記録を保持する
- [x] SATORIのPOSIX ABIを`arm64/x86_64` Universal 2 helperへ静的リンクする
- [x] JSON Lines境界をUTF-8、SATORI内部ワイヤをCP932として変換する
- [x] `SatoriAdapter`を通常のGhostManager起動・終了・timeout復旧へ接続する
- [x] graceful unloadでSATORIの終了処理とsavedata保存を完了してからhelperを終了する
- [x] `shiori.version/encoding/forceencoding/escape_unknown`をNative境界へ反映し、里々の`escape_unknown`を往復復元する
- [x] `sakura.name2`、`makoto`、scope別`balloon.defaultsurface`を`GhostConfiguration`へ保持する
- [x] 実SATORI fixtureでOnBoot、日本語応答、Unicode escape、savedata生成を自動試験する
- [x] Xcodeビルドで`satori_core`を署名・同梱する

P1は2026-07-13に完了。

## P2受け入れ条件

- [x] 表示直前に環境変数展開 → `OnTranslate` → ghost MAKOTO → shell MAKOTOの順で変換する
- [x] `MAKOTO/2.0`の`TRANSLATE Sentence`と`String`ヘッダをNative XPCのraw backendで往復する
- [x] SSTPの`notranslate`を尊重し、`sstp.alwaystranslate=1`の場合だけSSTP表示を強制変換する
- [x] `OnTranslate`へ原因、元イベントID、元Reference群を仕様の区切りで渡す
- [x] SSTP由来の`Sender`、`SecurityLevel`、`SecurityOrigin`を`OnTranslate`へ継承する
- [x] `shiori.cache=1`のゴースト切替でruntimeをbounded LRUに保持し、Suspend/Restoreを通知する
- [x] `shiori.cache=0`、明示unload/reload、アプリ終了、LRU evictionでは`OnDestroy`後にunloadする
- [x] SATORI/YAYAがゴーストローカルと共通のSAORI検索パスを使用する
- [x] 配布物中のWindows SAORI名を`.dylib/.so`へ安全に代替する
- [x] 実SATORI＋外部SAORI native fixtureの呼び出しを自動試験する
- [x] 第三者配布の里々ゴーストで起動・会話・終了を確認する

P2は2026-07-14に完了。第三者配布ゴースト`9-1`の複製上で、OnBoot、ダブルクリック会話、SAORIメニュー、Windows SAORI呼び出し時の安全な継続、OnClose、unload、savedata生成を確認した。

## P3受け入れ条件

- [x] FMOレコードをゴースト固有の32文字IDで公開し、`modulestate`をUKADOCのモジュール名＋状態形式で出力する
- [x] Owned SSTPのIDを通知済み`uniqueid`またはFMO IDと照合し、対象ゴースト一致時だけlocalへ昇格する
- [x] 外部OriginからのOwned昇格を拒否し、TCP待受を設定したloopbackアドレスへ実際にbindする
- [x] 欠番を含むSSTP `ReferenceN`を添字を崩さずSHIORIへ渡す
- [x] SSTPのNOTIFY種別とSHIORI応答ヘッダを完全応答ブリッジで保持する
- [x] 翻訳後の実再生スクリプトとSSTP応答`Script`を一致させ、マルチゴースト時の応答対象を固定する
- [x] Native SHIORI dylibの実fixtureでload/request/unloadを継続試験する
- [x] 同じNative fixtureを埋め込みXPCの別PIDで実行する（`nativeDylibFixtureRunsThroughEmbeddedXpcService`）
- [x] SHIORI 2.x実fixtureで3.0写像と応答ヘッダ保持を継続試験する

P3は2026-07-15に完了。FMO／Owned SSTP境界、疎なReference伝播、翻訳応答整合、Native／SHIORI 2.x実fixture、およびembedded XPCの別PID実fixture往復まで確認した。XPCサービス側の公開protocol不一致は修正済み。

### P3最終検証記録

`xcodebuild -project Ourin.xcodeproj -scheme Ourin -derivedDataPath /private/tmp/Ourin-P3-DerivedData CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO -only-testing:OurinTests/ShioriLoaderTests test` を実行し、`** TEST SUCCEEDED **`。`nativeDylibFixtureRunsThroughEmbeddedXpcService()`、Native dylibのload/request/unload、SHIORI 2.x写像テストを確認した。

## ワイヤ応答

| 項目 | 状態 | テスト/実装 |
|---|---|---|
| GET / NOTIFY、CRLF＋空行終端 | 済 | `ShioriWireCodec` |
| Charset / Sender / ID / ReferenceN | 済 | `ShioriRuntimeTests` |
| Value / ValueNotify | 済 | `ShioriRuntimeTests` |
| Reference0以降の複数応答 | 済 | `ShioriWireCodec`, `SSTPDispatcher` |
| Marker / Age / BalloonOffset / ErrorLevel | 実装済・回帰拡充待ち | `SSTPDispatcher.mapShioriResponse` |
| CP932強制・未知文字escape | 済 | Native全境界、SATORI実fixture |

## ライセンス境界

- ninix-kagariは挙動・構造の参照および差分試験に限定し、GPL実装をOurinへコピーしない。
- YAYA/里々等の上流を取り込む場合は固定リビジョンとLICENSE/NOTICEを同時に保持する。
