# 後方互換 統合計画（LEGACY_COMPAT_INTEGRATION_PLAN）

作成日: 2026-12-13
対象: 開発版 0.4.0（build 25）、ブランチ `fix/yaya-compat-and-character-layout`
状態: 計画のみ。決定事項は 2026-12-13 に確定（§5）。この文書の時点で実装・設定の変更は行っていない。

## 0. 位置付け

Ourin が受け入れる「旧いもの」の範囲を、次の 8 項目で広げるための計画。項目ごとに現状、完了条件、作業、検証、要決定事項を置く。

| ID | 項目 | 目標 |
|---|---|---|
| WS-A | Ourin 自身の旧版からの引き継ぎ | 0.1〜0.3 の利用者データが 0.4 以降で失われないことを試験で保証する |
| WS-B | SHIORI 2.x | 変換層の未接続経路を埋め、実配布ゴーストで確認する |
| WS-C | 偽春菜・SHIORI 1.x | 当時の配布物を解析し、本体の挙動まで再現する |
| WS-D | 追加栞 7 種の同時起動 | 同じ栞を使う複数ゴーストを同時に動かす |
| WS-E | `embedrestart` とベースウェアの名乗り | SSP の版数で分岐するゴーストが新しい経路を使えるようにする |
| WS-F | SSP 完全互換 | 「完全」を台帳で定義し、差分を計測して潰す |
| WS-G | FineFMO、IP Messenger／MsgSender、`mcp.exe` | 保留・対象外の判定を見直し、実装対象に戻す |

**過去の判定からの変更点**　FineFMO（[#124](https://github.com/eightman999/Ourin/issues/124)）、IP Messenger／MsgSender（[#122](https://github.com/eightman999/Ourin/issues/122)）、`mcp.exe`（[#114](https://github.com/eightman999/Ourin/issues/114)）は 2026-08-19 に「P3、実装しない」と記録した。本計画はこの 3 件を対象に戻す。着手時に各 Issue と [KNOWN_ISSUES](KNOWN_ISSUES_ja-jp.md)、[STUB_COMPLETION_PLAN](STUB_COMPLETION_PLAN_ja-jp.md) の該当行を更新する。

**検証の層**　[KNOWN_ISSUES](KNOWN_ISSUES_ja-jp.md) と同じく「実装済み」「自動試験済み」「実ゴーストで確認済み」「公開版で解消済み」を分けて記録する。未検証を対応済みとも非対応とも書かない。

**守る制約**　[AGENTS.md](../AGENTS.md) のとおり、ゴーストのデータを書き換えて症状を隠さない。資料で確認できない値や構文を推測で実装しない。配布物はリポジトリに同梱せず、SHA-256 と入手元だけを記録する。

## 1. 現状（2026-12-13 に実装と照合）

| 項目 | 現状 | 根拠 |
|---|---|---|
| バンドル ID・サンドボックス | v0.2.0-beta.1、0.3.0（`a258e42`、タグなし）、現行の 3 点で `furin-lab.Ourin`、サンドボックス無効、最低 macOS 13.0 のまま | `Ourin.xcodeproj/project.pbxproj:516`、`Ourin/Ourin.entitlements` |
| 保存先 | 基準は `~/Documents/Ourin`。Documents が使えないときだけ `~/Library/Application Support/Ourin` | `Ourin/NarInstall/Paths.swift:58-76` |
| 旧保存先からの移行 | 旧 Application Support と旧サンドボックスコンテナ 2 か所から 9 フォルダを一度だけ移す。成功後に `.migrated_v1` を置く | `Ourin/NarInstall/Paths.swift:123-190` |
| 移行の試験 | なし。テスト時は移行処理が先頭で return する | `Ourin/NarInstall/Paths.swift:127-128` |
| SHIORI 2.x | 3.0 の要求を 2.0／2.2／2.3／2.4／2.5 に変換する層がある。判定は `shiori.version` か `GET Version SHIORI/2.0` の応答 | `Ourin/USL/Shiori2CompatAdapter.swift:18-24`、`:75-85` |
| SHIORI 1.x・偽 AI | 実装コードに痕跡なし。配布物の DLL からエクスポートは判明（§2） | `getresponse`・`getaistring`・`SHIORI/1.` を検索して 0 件 |
| 追加栞 7 種 | エンジンがプロセス内 singleton。2 回目の `loadu` は拒否される | `engines/additional/verify.py:69`、[ADDITIONAL_SHIORI](ADDITIONAL_SHIORI_ja-jp.md) |
| XPC の分離 | `ServiceType=Application` だけ。接続ごとの別プロセスは保証されない | `OurinShioriXPCService/Info.plist:17-21` |
| 名乗り | `basewareversion` は Reference0=アプリの版、Reference1=`Ourin`。Reference2 は送っていない。切り替える設定はない | `Ourin/Ghost/GhostManager.swift:6327-6332`、`Ourin/Property/BasewarePropertyProvider.swift:7-11` |
| `embedrestart` | 実装と単体試験あり。実ゴーストでは未確認 | `Ourin/Ghost/GhostManager.swift:3886`、`EmbedRestartTests` |
| FMO | POSIX 共有メモリ `/ourin_fmo` とセマフォ `/ourin_fmo_mutex`。名前は引数で差し替えられる | `Ourin/FMO/FmoManager.swift:121-122`、`:171` |
| SSTP の FINE | メソッドとして実装済み | `Ourin/SSTP/SSTPDispatcher.swift:182` |
| IP Messenger | プロトコル実装なし | [#122](https://github.com/eightman999/Ourin/issues/122) |
| MCP | 固定応答のスタブを 2026-08-12 に削除。`/api/mcp/v1` は 404 | [STUB_COMPLETION_PLAN](STUB_COMPLETION_PLAN_ja-jp.md) 89 行目 |
| SSP との照合 | 2.9.47 まで変更点を個別に照合。Windows 版との全件比較はしていない | [COMPATIBILITY_CURRENT](COMPATIBILITY_CURRENT_ja-jp.md) |

**文書の不一致**　[AGENTS.md](../AGENTS.md) と [RELEASE_GATES](RELEASE_GATES_2026-10-25.md) の 272・290 行目は、保存先を `~/Library/Containers/furin-lab.Ourin/Data/Library/Application Support/Ourin/` と書いている。これはサンドボックス期の場所で、現行の実装とは違う。A-5 で直す。

## 2. 互換の基準線

「何に対する互換か」を 3 つの時期で分ける。

| 基準線 | 時期 | 資料の状態 |
|---|---|---|
| 偽春菜期 | 2000-05-25 公開〜2001-01-31 公開停止 | 仕様書は見つかっていない。SHIORI/1.0・1.1 は原典の目次で「deleted」。phase 35 と 37.52 の配布物は手元にある |
| MATERIA period 583 | 2002-06-22 の最終版 | 原典サイトに仕様が残る。SHIORI 2.0〜2.5、MAKOTO、SSTP、SERIKO、INSTALL |
| SSP 2.9.47 | 2026-12 時点の最新 | UKADOC と公式配布、[更新履歴](https://changelog.de10.moe/) |

時期の日付は [Wikipedia「伺か」](https://ja.wikipedia.org/wiki/%E4%BC%BA%E3%81%8B) の「名称の変遷」による。名称は「偽ペルソナウェア with "偽春菜"」（2000-05-25〜12-25）、「あれ以外の何か with "偽春菜"」（2000-12-28〜2001-01-25）、「何か」（2001-08-05〜）、「伺か」（2002-04-14〜）と変わった。

### 原典で確認できたこと

[原典の SHIORI 仕様](http://usada.sakura.vg/contents/shiori.html)と[仕様の索引](http://usada.sakura.vg/contents/specification.html)を 2026-12-13 に取得した。取得結果は Shift_JIS の文字化けが残っており、ASCII の宣言と版番号だけを確定として扱う。日本語の本文は C-1 で取り直す。

| 対象 | 原典の記載 |
|---|---|
| SHIORI/1.0 | 目次に「deleted」。独立した節はない |
| SHIORI/1.1 | 目次に「deleted」。エクスポートは `HGLOBAL __cdecl getresponse(HGLOBAL h, long len)` だけ。会話のための仕様とある |
| SHIORI COMMUNICATE/1.1 | 目次に「deleted」。本文は HTML コメントで無効化されている可能性がある |
| SHIORI/2.0 | `load(HGLOBAL, long)`、`unload()`、`request(HGLOBAL, long*)`。受け渡しは `GMEM_FIXED` |
| SHIORI/2.1 | 目次に「deprecated」。310 Communicate も deprecated |
| SHIORI/2.2〜2.5 | イベント、ゴースト間対話、TEACH、`GET String` |
| MAKOTO | 目次に 1.0 と 2.0。2.0 は SHIORI と同じ 3 関数。1.0 の本文は取得できていない |
| SSTP | NOTIFY 1.0・1.1、SEND 1.1〜1.4、EXECUTE 1.0〜1.3、COMMUNICATE 1.1・1.2、GIVE 1.1（deprecated） |
| SERIKO | 1.2〜1.10。MAYUNA 1.0〜1.2 |
| INSTALL | 1.0、1.1（deleted）、1.2〜1.4 |

### 配布物で確認できたこと（2026-12-13、静的解析）

偽春菜期の配布物 2 本を、実行せずに展開して読んだ。どちらも CAB を埋め込んだ自己展開形式。

| ファイル | SHA-256 | 中身 |
|---|---|---|
| `ha3735h952000p35.exe` | `580438e734a46149eb0cbd1ca3a1aa55c7de8d49be5204e5096293eb5fbce3c7` | 「あれ以外の何か with "偽春菜" v3.7.35h.95-2000 phase 35」本体。91 ファイル。`sakura.exe` のビルド表記は 2001-01-05 |
| `ha3737h952000p3752pt010117diff.exe` | `cad0a68e59e2e6faaac0e851a557d411b0993be8b77857c77b3b335292c8e79a` | 「v3.7.37h.95-2000 phase 37.52 publictest 010117-A」差分。ビルド表記は 2001-01-17 |

この 2 本は、偽 AI が SHIORI/1.1 へ移行した phase 37.01（2001-01-15）をまたいでいる。

**`data/shiori.dll` のエクスポート**

| 版 | 関数 |
|---|---|
| phase 35（偽 AI） | `load`、`construct`、`destruct`、`getaistate`、`getaistring`、`getaistringrandom`、`getaistringfromtargetword`、`getword`、`getmatchword`、`getdms`、`setupnametable` |
| phase 37.52（SHIORI/1.1） | 上の 11 個に加えて `getversion`、`getresponse`、`getimpression` |

- `getversion` は文字列 `SHIORI/1.1` を返す。
- 入口の逆アセンブルから、呼び出し規約は cdecl、文字列は `GlobalAlloc`（フラグ 0x40）した領域で返し、長さを引数のポインタへ書くと読める。SHIORI/2.0 の `request` と同じ受け渡し。
- 各関数の宣言と動作は [偽春菜期の配布物の互換仕様メモ](NISEHARUNA_COMPAT_SPEC_ja-jp.md) にまとめた。`getresponse` の第 2 引数は長さへのポインタで、原典の Pascal の宣言（`var len`）と一致する。

**ほかのモジュール**

| ファイル | エクスポート | 備考 |
|---|---|---|
| `sakura.exe` | なし | Delphi 製。`mai.dll`、`ayu.dll`、`tomoyo.dll`、`sakura.dll`（37.52 では `kano.dll`）を静的に読み込む |
| `sakura.dll` | `loadsakura`、`loadsakuraplain`、`loadsakuraplainmemory`、`releasesakura` | 画像の読み込みと復号。37.52 で `kano.dll`（`load`、PNG から BMP への変換だけ）に置き換わる |
| `tomoyo.dll` | `loadtomoyoplain` | 同上 |
| `mai.dll` | `random`、`randomize`（37.52 で `getmd5` 追加） | |
| `ayu.dll` | `execute` | SNTP（UDP 123 番）による時計合わせ |
| `data/makoto.dll` | `execute`、`load`、`unload` | `\h` と `\u` の区間ごとに言い換えの表を当てる。MAKOTO/2.0 の `request` より前の形 |
| `data/piro.dll` | `getversion`、`getprofile`、`getdescript`、`getnews`、`getscript`、`getsongresponse`、`override2`、`onmouseclick`、`onmousemove`、`onmousewheel`、`onfiledrop`、`onsecondchanged`、`onminutechanged`、`load`、`unload` | 台本の供給役（`PIRO/1.0`）。本体が `getscript` に `#キー` を渡して台本を引く。同梱版のマウス系の関数は何もしない |
| `plugin/*/*.dll`（20 本） | `execute`、`getversion`、`load`、`unload` | ヘッドラインセンサー（`HEADLINE/1.0`）。接続先と台詞は同名の `.ddt` にあり、本体が読む |

**データ**

暗号化は 1 方式だけで、2 版の暗号化ファイル 73 個すべてを復号して中身で確かめた。

- **方式**：Delphi の乱数（`seed = seed × 0x08088405 + 1`、上位 8 ビットを使用）との XOR。種はファイルサイズ×倍率で、鍵の表はない。倍率は `data/` の `.dat` と `.dap` が 1、`profile/*.dat` が 3、`plugin/*/*.ddt` が 4。
- **画像（`.dap`）**：復号すると PNG。サーフェスは 305×400 の 24 ビットで、アルファはない。左上の画素と同じ色が透過になる。
- **台本（`script.dat`、`.ddt`）**：先頭行が `[SAKURA]`。`#キー` の行の次から、空行か次の `#` 行の手前までが値。値が `countN` なら `#キー`＋0〜N−1 の乱数で引き直す。
- **辞書（`ai0.dat`〜）**：1 語が 17 行の固定レコード。見出し語、品詞タグ（`\ms` など）、関連語のリストが並ぶ。
- **`surface*s.dat`**：平文の 3 行で、頭・顔・胸の当たり判定の矩形。
- **`surface*r.dat`**：ウィンドウの形（Win32 の `RGNDATA`）のキャッシュ。画像から作り直せるので読む必要はない。
- **`timing.dat`**：`年,月,日,時,分,台本`。発火した行を消して実行中に書き戻される。
- **`updates.dau`**：`ファイル名,数値,数値,数値,CRC`。5 列目は暗号化されたままのファイルの CRC-16。2〜4 列目は日付ではなく 3 要素の版番号として比較される。
- **phase 37.52 の違い**：方式と倍率は同じ。復号の場所が `sakura.dll` から `sakura.exe` へ移り、`kano.dll` は PNG から BMP への変換だけを行う。
- **未解決**：辞書のタグの細かい意味と文の生成規則、`ais.dat`・`ai10.dat`・`aiw.dat` の使われ方。`surface*a.dat`（アニメーション）と `.ddw`（音声）は検体に実物がなく、読み込み側のコードを読んだだけ。同梱の `updates.dau` は 13 行中 10 行の CRC が手元のファイルと合わない。

詳細な仕様メモと復号スクリプトは解析拠点の `C:\RE\repo\notes`・`C:\RE\repo\scripts\niseharuna` にある。
- 37.52 の差分で `balloon/air`・`classic`・`kanon` に PNG と `descript.txt` が加わる。phase 35.91 の「バルーンスキン仕様」に対応する。

**本体の文字列から読めること**

- SSTP の応答は `SSTP/1.0 400 Bad Request`、`408 Request Timeout`、`409 Conflict`、`503 Service Unavailable`、`541 Black Listed`。ヘッダーは `Sender:`、`Script:`、`Option:`、`Document:`、`Songname:`、`Sentence:`。`sstpblack.lst` と `sstp.log` を使う。
- `%d (m:%d k:%d d:%d e:%d) Neurons / %d Synapses.` という書式がある。SHIORI/2.0 の `GET Status` が返す 6 値と同じ並び。
- 変数に `%selfname`、`%selfname2`、`%songname`、`%screenwidth`、`%screenheight`、`%dms` がある。

**年表（phase）**　[当時の年表の保存版](https://ukagaka.neocities.org/history/niseharuna)と[利用者の記録](https://blog.osakana.net/archives/6406)による。年表のページは一部が文字化けしている。

| phase | 日付 | 内容 |
|---|---|---|
| 8 | 2000-08-21 | 「偽 AI」が登場 |
| 24 | 2000-11-25 | AI を DLL に分離、DLL のネットワーク更新 |
| 26.07 | 2000-12-07 | bmp 以外（png・jpg）のサーフェス |
| 28.08 | 2000-12-19 | 暗号化ファイル |
| 31.51 | 2000-12-23 | ヘッドラインセンサーとプラグインの仕様、SSTP サーバー |
| 34.97 | 2001-01-05 | SSTP/1.1 |
| 35.91 | 2001-01-09 | バルーンスキン仕様 |
| 37.01 | 2001-01-15 | 偽 AI が SHIORI/1.1 に移行 |
| 39.42 | 2001-01-24 | SKIN・GHOST・SHELL の概念を整理 |
| 40.00 | 2001-01-26 | 最終の公開系列。2001-02-05 に配布終了 |

## 3. ワークストリーム

規模は小（数日）、中（1〜2 週）、大（それ以上）の目安。

### WS-A　Ourin 旧版からの引き継ぎ

**完了条件**　公開済みの各版のデータを置いた状態から現行版を起動し、設定・ゴースト・保存データが保持されることを自動試験で確認できる。

**確認できたこと**

- バンドル ID、サンドボックス設定、基準フォルダは 0.1.0-beta.1 から変わっていない。
- UserDefaults のキーは v0.2.0-beta.1 から追加だけで、削除・改名はない（文字列リテラルで比較。動的に組み立てるキーは対象外）。
- YAYA のセーブは旧 Ourin 形式（JSON）を読み書きでき、公式形式を更新する前に `.ourin-original` へ退避する。旧版の `yaya_variable.cfg` は、新しい場所にファイルがないときだけ読む。`YayaEmily4RegressionTests` と `YayaDictionaryCompatibilityTests` が対象。
- SaveShare（`.ssg`）は旧 Ourin の生 deflate 形式も読める。
- 0.1.0（build 22）→ 0.2.0（build 23）は実 ZIP で 5 種の canary の保持を確認済み（[RELEASE_NOTES_0.2.0](RELEASE_NOTES_0.2.0_ja-jp.md)）。

**欠けていること**

- 0.2.0 → 0.3.0 → 0.4.0 の更新検証の記録がない。
- `migrateLegacyDataIfNeeded` に試験がない。
- `.migrated_v1` ができた後に旧コンテナへ残ったデータは再移行されない。
- ゴーストの位置と着せ替え状態を Swift 側で保存する実装を特定できていない。
- ダウングレード（0.4 で保存した後に旧版へ戻す）は未確認。新規の YAYA セーブは公式形式で作るため、旧版が読めない可能性がある。
- Windows DLL の許可と `OurinPreviousGhostPaths` は絶対パスを持つ。フォルダを移動すると無効になる可能性がある。

**作業**

- [ ] A-1（小）移行処理のホームと基準フォルダを差し替え可能にし、試験を足す。移動先に同名がある場合の skip、一部失敗時の再試行、センチネルを対象にする。
- [ ] A-2（中）v0.2.0-beta.1 と 0.3.0 の実ビルドで作ったデータを一時ホームへ置き、現行版で起動する canary 試験を作る。0.2.0 のリリースで使った 5 種を基準にする。
- [ ] A-3（小）`OurinGeneralSettings`、`OurinStartupGhost`、`OurinRateOfUseRecords.v1` の旧版形式をフィクスチャにし、デコードの回帰試験を足す。
- [ ] A-4（小）位置・着せ替え・起動回数の保存場所を特定して、この文書の「欠けていること」を更新する。
- [ ] A-5（小）[AGENTS.md](../AGENTS.md) と [RELEASE_GATES](RELEASE_GATES_2026-10-25.md) の保存先の記述を実装に合わせる。
- [ ] A-6（小）ダウングレードは保証しない（決定済み）。「導入前にバックアップ」の案内をリリースノートに維持する。
- [ ] A-7（小）v0.3.0 のタグを `a258e42` に付けるかを決める。

### WS-B　SHIORI 2.x

**完了条件**　2.x の栞を使う実配布ゴースト 3 作品以上で、起動・会話・終了・再起動を確認する。変換層の各コマンドに、発行元から応答の反映までを通す試験がある。

**欠けていること**

- 変換の受け口はあるが、発行元が見つからないものがある。`GET Word`、`GET Status`、`GET String`、`TEACH`、ユーザー入力の `GET Sentence 2.0`（`OnTalkRequest` は `EventID.swift:379` の定義だけ）。
- 応答の `To:` を `Reference0` へ写すだけで、相手ゴーストへの COMMUNICATE へつないでいない（`Shiori2CompatAdapter.swift:298`）。
- `BalloonOffset` を 2.x の応答として適用していない。
- 2.2 のイベント一覧にないイベントは送らずに 204 として扱う（`Shiori2CompatAdapter.swift:262`）。SSP が 2.x の栞へ何を送るかは未確認。
- 2.6 に固有の仕様は原典にない。`TRANSLATE Sentence SHIORI/2.6` の有無は要検証。
- `Sender` は `Ourin`、`Charset` は Shift_JIS に固定。
- `ShioriLoader.swift:580-637` に、Ourin が 2.x の要求を受ける側の別実装が残っている。

**作業**

- [ ] B-1（中）発行経路をつなぐ。単語は `%ms` などの環境変数展開、文字列は SHIORI Resource の取得、TEACH は教え込み入力、ユーザー入力は入力ボックスから。
- [ ] B-2（中）`To:`＋`Age:` の応答を相手ゴーストへの COMMUNICATE として配送する。Age を増やす規則を試験する。
- [ ] B-3（小）`BalloonOffset` を応答ごとに適用する。
- [ ] B-4（小）2.6 の実挙動を調べる。資料は華和梨・里々・美坂のソースと SSP の実応答。結果を [SHIORI_2X_COMPAT_SPEC](SHIORI_2X_COMPAT_SPEC_ja-jp.md) の §9 に書く。
- [ ] B-5（小）イベントの許可リストを、SSP が 2.x の栞へ送る範囲に合わせる。
- [ ] B-6（小）2.x の要求を受ける側の旧実装と変換層の役割を整理し、重複を解消する。
- [ ] B-7（大）2.x 期の実配布ゴーストを集めて試験する。内蔵の華和梨・里々・美坂・偽栞と、Windows DLL のエミュレーターの両方で動かす。結果は [COMPATIBILITY_CURRENT](COMPATIBILITY_CURRENT_ja-jp.md) に作品ごとに書く。

### WS-C　偽春菜・SHIORI 1.x

**目標（2026-12-13 決定）**　当時の本体の挙動まで再現する。DLL とデータを動かすだけでなく、`sakura.exe` の起動手順、トークの間合い、メニュー、SSTP、ヘッドラインまでを対象にする。

**完了条件**　phase 35 と phase 37.52 の配布物を Ourin に読み込ませ、起動、ランダムトーク、クリックへの反応、SSTP の受信、ヘッドライン、終了が、元の本体と同じ台本と同じ表示になる。比較の基準は、利用者が元の本体を動かして取った画面とログ。

**扱いの規則**

- 配布物の `exe` と DLL は、解析の作業では実行しない。静的解析だけで進める。元の本体を動かす必要がある観察は、利用者が隔離した環境で行う。
- Ourin 上で DLL を動かすのは、既存の Windows DLL エミュレーター（別プロセス、パスと SHA-256 の個別許可）の中だけ。
- 逆コンパイルの結果と復号したデータは、解析拠点の非公開リポジトリに置く。Ourin のリポジトリへ入れるのは、そこから書き起こした仕様メモと独自の実装だけ。
- 同梱のキャラクター画像と辞書は再配布しない。本家は 2001-01-31 に公開を停止している。

**C-0　解析拠点（小。最初にやる）**

6fwindows（Windows 11、Core i5-7500、メモリ 16 GB）の `C:\RE` に 2026-12-13 に作成した。winget は SSH 経由でソースを開けなかったため、各公式の配布物を直接取得し、公開されている SHA-256 と照合して展開した。インストーラーは使っておらず、システム設定は変えていない。

| 場所 | 中身 |
|---|---|
| `C:\RE\tools\ghidra_12.2_PUBLIC` | Ghidra 12.2（NSA の GitHub リリース） |
| `C:\RE\tools\jdk-25.0.5.1+2` | Eclipse Temurin JDK 25。Ghidra 12.2 は JDK 25 以上が必須 |
| `C:\RE\tools\jdk-21.0.13.1+2` | Eclipse Temurin JDK 21。Ghidra 12.2 では使えず、未使用 |
| `C:\RE\tools\python` | Python 3.14.11 の embeddable 版。3.13 は Windows 向け配布が終了していた |
| `C:\RE\tools\git` | MinGit 2.56.1 |
| `C:\RE\tools\7zip` | 7-Zip 26.06 の単体実行版 |
| `C:\RE\tools\idr` | IDR 本体と Delphi 2〜7 用の知識ベース。SHA-256 は同じフォルダの `idr_sha256.txt` |
| `C:\RE\samples\niseharuna` | 展開済みの 2 版 188 ファイルと `SHA256SUMS.txt` |
| `C:\RE\repo` | 成果物用の Git リポジトリ（初期化のみ、コミットなし） |
| `C:\RE\dl` | 取得した配布物の原本 |

- [x] 作業フォルダを作る（道具、検体、出力、成果物リポジトリ）。
- [x] Ghidra と JDK を入れ、ヘッドレス解析が動くことを確認する。
- [x] Python、Git、7-Zip を入れる。
- [x] IDR（Delphi 用）を置く。利用者の了承を得て、公式リポジトリ（crypto2011/IDR）のコミット `03f38fc` から取得した。全 20 ファイルを GitHub のブロブハッシュと照合し、Microsoft Defender の検査で検出なし。画面操作のツールで、まだ起動していない。
- [x] 展開済みの 2 版を検体として置き、SHA-256 の台帳を作る。
- [x] 全モジュールをヘッドレスで逆コンパイルし、関数一覧と出力をリポジトリに入れる。2 版 15 モジュール、失敗 0 件。出力は `C:\RE\repo\decomp\niseharuna`、再実行は `C:\RE\repo\run_niseharuna.cmd`。

| モジュール | phase 35 の関数数 | phase 37.52 の関数数 |
|---|---:|---:|
| `sakura.exe` | 1,839 | 1,926 |
| `shiori.dll` | 530 | 575 |
| `piro.dll` | 531 | 549 |
| `sakura.dll`／`kano.dll` | 765 | 751 |
| `tomoyo.dll` | 971 | 差分に含まれない |
| `makoto.dll` | 443 | 差分に含まれない |
| `mai.dll` | 142 | 154 |
| `ayu.dll` | 160 | 差分に含まれない |
| プラグイン 2 本（`moonphase`、`rouso`） | 431、442 | 未解析 |

関数数には Delphi の実行時ライブラリが含まれる。プラグインは 20 本のうち代表 2 本だけを解析した。

**C-1　資料の確定（小〜中）**

- [ ] 原典 4 ページ（`shiori.html`、`makoto.html`、`sstp.html`、`sakurascript.html`）を生バイトで保存し、Shift_JIS として読み直す。
- [ ] Internet Archive で 2000〜2001 年の版を探し、「deleted」になる前の SHIORI/1.0・1.1 と MAKOTO/1.0 の本文を回収する。
- [ ] 当時の開発メーリングリストの記録と、ヘッドラインセンサーの仕様ページを読む。
- [ ] ほかの phase の配布物（phase 40.01 の差分、2001 年 5 月の試験版）を入手するかは利用者が決める。

**C-2　MATERIA 期の基準（中）**

原典に残る範囲を、現行の実装と突き合わせる。

- [ ] SSTP の版ごとの差（SEND 1.1〜1.4、NOTIFY 1.0・1.1、EXECUTE 1.0〜1.3、GIVE 1.1、COMMUNICATE 1.1・1.2）を表にし、未対応を埋める。
- [ ] SERIKO 1.2〜1.10 と MAYUNA 1.0〜1.2 の旧構文を、`SerikoParser` の試験で版ごとに確認する。
- [ ] INSTALL 1.0・1.2〜1.4 の `install.txt` を試験する。
- [ ] MAKOTO/2.0 を実モジュールで確認する。
- [ ] 当時の桜スクリプトのタグ一覧を現行のパーサーへ通す。

**C-3　モジュールの仕様化（中。C-0 が前提）**

- [x] 偽 AI の 11 関数と SHIORI/1.1 の 3 関数について、各引数の意味、文字コード、メモリの解放責任、呼ばれる順序を確定する（2026-12-13）。
- [x] `makoto.dll`、`piro.dll`、プラグイン、`ayu.dll`、`mai.dll` も同じ形で書く。
- [x] 結果を [仕様メモ](NISEHARUNA_COMPAT_SPEC_ja-jp.md) にまとめる。推定と確定を分けて書く。
- [ ] 残った推定（`getdms` の語順、`getword` のエスケープ、`piro.dll` の `load` の整数、`sakura.dll` と `tomoyo.dll` の引数）を確定させる。
- [ ] phase 37.52 の本体を逐条で追い直す。現状は関数の対応が phase 35 と同じことまでの確認。

**C-4　データ形式（中〜大。C-0 が前提）**

- [x] 暗号化データの復号手順を解読し、Python で独自に実装する。2 版の 73 ファイルすべてを復号して、PNG または Shift_JIS のテキストになることを確認した（2026-12-13）。
- [x] サーフェス、台本、辞書、間合い、プラグインの定義、更新一覧の形式を解析拠点の仕様メモに書く。
- [x] 解析拠点の仕様メモを Ourin の `docs/` 用に[書き起こす](NISEHARUNA_COMPAT_SPEC_ja-jp.md)。
- [x] 辞書のタグと文の生成規則を読む（2026-12-14）。文型は DLL のコードの中にあり、phase 35 が 199 個、phase 37.52 が 210 個。Python の参照実装を実辞書で動かし、破綻がないことを確かめた。要点は[仕様メモ](NISEHARUNA_COMPAT_SPEC_ja-jp.md)の §3.3〜§3.5。別系統のモデルによる逆アセンブルとの照合で、文型の抽選、種の入れ直し、空白の置換、品詞の部分一致を裏付けた。
- [x] 文生成を Ourin でどう持つかを決める（2026-12-14）。文型と定型句は同梱せず、利用者の手元の `shiori.dll` から読み込み時に静的に取り出す。実行時にエミュレーターは使わない。実装言語は Swift。
- [x] ランダムトークの文生成を Swift で実装する（2026-12-14）。`NiseHarunaShioriImage.swift`（PE と x86 の読み取り）、`NiseHarunaSentenceProgram.swift`（文型の取り出し）、`NiseHarunaSentenceGenerator.swift`（生成）。取り出した文型は Python の解析結果と 2 版とも完全に一致し、生成結果は Python の参照実装と 6 条件・各 2 千〜2 万文でバイト単位に一致した。
- [x] `getresponse`、`getimpression`、`getword`、`getdms`、`getmatchword`、`getaistate` を Swift で実装する（2026-12-14）。応答の定型句 67 個は DLL から位置を指定して読む。Python の参照実装と 2 版・2 種の種でバイト単位に一致。`NiseHarunaTests` と `NiseHarunaSentenceTests` は合わせて 84 件合格。不具合と見られる挙動は既定で再現し、切り替えで一部を直せる。
- [x] 元の DLL の出力との突き合わせ（2026-12-14、利用者の了承を得て実施）。`shiori.dll` と `mai.dll` を CPU エミュレーターで動かし、文生成と応答系の全行が 2 版とも Swift 実装と一致した。条件と限界は[仕様メモ](NISEHARUNA_COMPAT_SPEC_ja-jp.md)の §3.3。phase 35 の `sakura.exe` と `piro.dll` も動かし、台本の検索、メタ文字列、起動・終了・初回起動・メニュー・時報の組み立てが一致した（§9。Swift 側を 3 か所直した）。
- [ ] 検体に実物がない形式（`surface*a.dat`、`.ddw`、`.ddp`、persona フォルダ）を、実物を入手して確かめる。
- [x] Ourin 側の読み込み（復号、PNG と透過、台本、当たり判定）を Swift で実装する（2026-12-13）。`Ourin/NiseHaruna/` の 3 ファイルで、`NiseHarunaTests` の 46 件が通る。phase 35 の実物では、暗号化ファイル 44 個の復号、台本のキーの検索、サーフェス 9 枚の透過の形が元の本体の保存したウィンドウ形状と画素単位で一致することを確かめた。
- [x] 読み込んだデータをゴーストとして表示する経路につなぐ（2026-12-14。C-6 の 2 項目め）。
- [ ] `timing.dat`、`news.dat`、`makoto*.lst`、`updates.dau`、バルーンの `descript.txt` の読み込みを足す。

**C-5　DLL を Ourin で動かす（中。C-3 が前提）**

2026-12-14 の決定で、製品の経路では元の DLL を動かさないことにした（`shiori.dll` も Swift で書き直し、文型は DLL から静的に取り出す）。以下の項目のうちエミュレーターに関するものは、開発時の突き合わせをする場合にだけ要る。当初の見立ては次のとおり。解析の結果、元の DLL を動かす必要があるのは `shiori.dll` だけと分かった。`piro.dll` と `makoto.dll` は規則が確定していて単純なので Swift で書き直す。プラグイン 20 本は対象のサイトが現存せず、`ayu.dll` はシステムの時計を変更する機能なので、どちらも実行の対象外とする。

- [ ] エミュレーターに偽 AI と SHIORI/1.1 の呼び出し種別を足す。判定はエクスポート表（`getaistringrandom` があり `request` がない、`getresponse` の有無で版を分ける）。
- [ ] 受け渡しは SHIORI/2.0 と同じ（cdecl、`GlobalAlloc` の領域と長さのポインタ）。`setupnametable` だけ NUL 終端の文字列 3 本を渡す。
- [ ] Delphi 製の DLL が使う Win32 API をエミュレーターが満たしているかを確認し、不足を埋める。`shiori.dll` は `mai.dll` も読み込む。
- [ ] `piro.dll` の台本の検索、`timing.dat`、`news.dat`、`makoto.dll` の言い換えを Swift で実装し、同じ入力で元の DLL の出力と一致することを試験する。
- [ ] 自作の DLL と配布物の DLL の両方で試験する。

**C-6　本体の挙動の再現（大。C-3〜C-5 が前提）**

- [ ] `sakura.exe` の挙動の仕様を書く。起動手順、タイマー、マウスへの反応、メタ文字列の展開、SSTP は[仕様メモ](NISEHARUNA_COMPAT_SPEC_ja-jp.md)の §6 に書いた。残りはメニュー、歌、ヘッドラインの巡回、ネットワーク更新、バルーンの描画、台本のタグの解釈。
- [x] Ourin に「偽春菜期の配布物」を読み込む経路を作る（2026-12-14）。`sakura.exe` のあるフォルダを Ourin で開くと、ゴースト用のフォルダへ取り込んで起動する（`NiseHarunaGhostInstaller`）。元のフォルダは変えず、写しから標準の `ghost/master` と `shell/master` を書き出すので、描画・当たり判定・バルーン・SSTP は既存の実装がそのまま使える。イベントから台本のキーへの変換は `NiseHarunaShioriRuntime`。試験は `NiseHarunaGhostTests`（取り込み、実行系、`GhostManager` での起動）で、偽春菜関連の 3 スイート合わせて 101 件合格。実アプリでは取り込みと起動、305×400 のキャラクターウィンドウとバルーンの表示までを確認した（画面の目視は未実施）。
- [x] 本体の動きを `sakura.exe` の解析に合わせる（2026-12-14）。メタ文字列 33 語、タグの解釈、起動の前置きとバイオリズムの分岐、終了、メニュー（ダブルクリック）、分ごとのランダムトークの抽選、経過時間の台本、なでた回数の数え方、選択肢の時間切れ、phase 35 の会話。詳細は[仕様メモ](NISEHARUNA_COMPAT_SPEC_ja-jp.md)の §9。
- [x] Ourin 本体：スクリプトは必ず本体側（スコープ 0）から始まるようにした（直前のスクリプトの `\1` を持ち越していた）。旧式の選択肢 `\q0[ID][題]` も読めるようにした。
- [x] 初回起動（`#firstboot`）、予定（`timing.dat`）、ニュース（`news.dat`）、話題の語、SSTP GIVE、バルーンの位置を実装する（2026-12-14）。
- [ ] まだ再現していない本体の動き：相方の位置（元は本体と重ねる）、文字送りの速さ。時計合わせ・更新・メール・ヘッドライン・壁紙は、通信先が現存しないかシステムの設定を変えるため対象外。音は同梱物にも台本にもない。
- [ ] phase 35 と phase 37.52 の差（偽 AI と SHIORI/1.1、バルーンスキン、`sakura.dll` と `kano.dll`）を版ごとに切り替える。
- [ ] 利用者が元の本体で取った画面とログを基準に、場面ごとに突き合わせる。

### WS-D　追加栞 7 種の同時起動

対象は灯、ese-shiori、偽栞、忍、翡翠、結奈、美坂。

**完了条件**　同じ栞を使う 2 体を同時に起動し、それぞれの辞書と保存が混ざらないことを試験で確認する。片方の異常終了がもう片方に影響しない。

**原因**　上流の実装がエンジンごとにプロセス内 singleton を持ち、`unload` にインスタンスの識別子がない。Ourin の XPC は接続ごとにセッションを作るが、接続ごとに別プロセスになる保証がない。`AdditionalShioriEngineTests.swift:72-98` は 2 つ目のロード失敗を許容している。

**方針**　1 ゴースト 1 子プロセスにする。SHIOLINK の経路は文 5.8 原本と Pasta で既に使っている。

- [ ] D-1（中）`loadu`／`request`／`unload` の ABI を呼ぶ汎用の SHIOLINK ホストを作る。雛形は `engines/aya5-original/shiolink.cpp` と `engines/plugins/akari_helper.cpp`。
- [ ] D-2（小）7 種の選択経路を `ShiolinkAdapter` へ向ける。分岐は `ShioriRuntimeFactory.swift`。
- [ ] D-3（小）ホストを Universal 2 でビルドし、`engines/package.sh` と署名の対象に加える。ほかの SHIOLINK エンジンと同じ隔離を適用する。
- [ ] D-4（小）試験を「2 つ目も成功し、状態が独立している」ことを必須にする形へ書き換える。保存の分離、片方の強制終了も対象にする。
- [ ] D-5（小）[ADDITIONAL_SHIORI](ADDITIONAL_SHIORI_ja-jp.md) と [KNOWN_ISSUES](KNOWN_ISSUES_ja-jp.md) の制限の記述を更新する。

**採らない案**　XPC サービスを接続ごとに別インスタンスにする方法は、別プロセスになることを確認できていない。D-1 で足りるので調査は後回しにする。

### WS-E　`embedrestart` とベースウェアの名乗り

**完了条件**　SSP_DOOM ver1.1 を実アプリで起動し、`\![embedrestart]` の経路で動くことをログで確認する。

**原因**　SSP_DOOM は `basewareversion` が `ssp` の 2.9.43 以上のときだけ `embedrestart` を使う。Ourin は `Ourin` と 0.4.0 を名乗るため、従来の `\![raise]` 経路になる。機能は実装済みで、欠けているのは名乗りだけ。

**案**　E-a に決定（2026-12-13）。

| 案 | 内容 | 影響 |
|---|---|---|
| E-a（採用） | ゴーストごとに「SSP として名乗る」を選べる設定を足す。既定は切 | 選んだゴーストだけ挙動が変わる。利用者の操作が要る |
| E-b | 全ゴーストに SSP として名乗る | 操作は不要。Windows 前提の分岐（hwnd、FMO、DLL の SAORI）に入るゴーストが出る |
| E-c | 名乗りは変えず、対応状況を別の通知で伝える | 既存のゴーストは参照しないため効果がない |

- [ ] E-1（小）UKADOC の `basewareversion` と `capability` の定義を読み、Reference0〜2 の形式を確定する。Reference2 は現在送っていない。
- [ ] E-2（中）E-a を実装する。名乗る版は、[COMPATIBILITY_CURRENT](COMPATIBILITY_CURRENT_ja-jp.md) で照合済みの SSP の版と同じ定数から取る。`baseware.name`・`baseware.version` プロパティも同じ設定に従わせる。
- [ ] E-3（小）`Sender` ヘッダーと SSTP の応答を同じ設定に含めるかを決める。
- [ ] E-4（小）SSP_DOOM で設定の入・切を切り替え、経路とフレームレートを比べる。
- [ ] E-5（小）SSP として名乗ったときに問題が出たゴーストを記録する欄を [COMPATIBILITY_CURRENT](COMPATIBILITY_CURRENT_ja-jp.md) に作る。

### WS-F　SSP 完全互換

**「完全」の定義（2026-12-13 決定）**　Windows 固有の機能があるため、全機能の一致は成立しない。本計画では次の 2 つを両方満たすことを完了とする。

1. UKADOC の全項目に、実装済みかつ検証済み、または理由付きの対象外、のどちらかの状態が付いている（F-1）。
2. 公開マトリクスの 19 作品で、Windows 版 SSP と要求ログ・画面を比べて差分が残っていない（F-3）。

**現在の計測手段の限界**　`SakuraScriptDocumentationCoverageTests` はリポジトリ内の仕様文書のタグ名がソースに現れることを確認するだけで、実行結果を見ない。`EventReferenceTableTests` は抜き取り検査。UKADOC との全件照合と、未対応の一覧はない。「対応 N 件／全 M 件」の記録もない。

**F-1　互換台帳（中。最優先）**

- [ ] 固定したコミットの [ukadoc-spec](https://github.com/ukatech/ukadoc-spec) から、桜スクリプトのタグ、SHIORI イベント、プロパティ、SSTP、`descript.txt` のキーを機械的に列挙する。
- [ ] 各項目に状態（実装、部分実装、未実装、対象外）、検証の層、試験名を付けた台帳を作る。
- [ ] 状態のない項目があると失敗する試験を置く。UKADOC の更新で項目が増えたら試験が落ちる。
- [ ] 台帳から件数を出し、[COMPATIBILITY_CURRENT](COMPATIBILITY_CURRENT_ja-jp.md) の冒頭に載せる。

**F-2　既知の差分（大。台帳ができてから順序を決める）**

| 分野 | 差分 |
|---|---|
| 桜スクリプト | `\![set,zorder]` と `\![set,sticky-window]` の複雑な組み合わせ、`\f` の未対応サブコマンド、`osuwari` の `active`、EQ による波形の加工 |
| SHIORI イベント | `OnKeyPress` の修飾キー単独、電源・ディスプレイ・セッションの実機での発火 |
| SERIKO・シェル | 画像マスク式の当たり判定、全アニメーションの時間進行、構文診断 |
| バルーン | アンカー装飾、可変改行、右側表示の実ゴースト確認 |
| SSTP | 複数ゴーストでの応答ヘッダーの振り分け、FINE の fallback（[#109](https://github.com/eightman999/Ourin/issues/109)） |
| NAR・更新 | 競合解決の画面、`vanishbymyself` と `updateother` の実環境確認 |
| カレンダー | 独自タイムゾーン、日内の繰り返し、繰り返し予定の登録 |
| Windows DLL | `CreateThread`、`_beginthread`、バインド済みの遅延インポート、転送エクスポート、独自の画面 |
| 保存 | クラウドセーブの自動同期（[#121](https://github.com/eightman999/Ourin/issues/121)） |
| 環境 | Intel 実機、macOS 13 の実機、実ゲームパッド、実音声合成 |

**F-3　Windows 版 SSP との突き合わせ（大。完了条件の一部）**

- [ ] 同じゴーストと同じ操作列を SSP と Ourin に与え、SHIORI の要求ログと画面を比べる仕組みを作る。SSP 側は、既に使っているネットワークなしの仮想マシンで動かす。
- [ ] 比較対象は起動通知の順序、イベントの Reference、桜スクリプトの再生結果の画像、タイミング。
- [ ] 公開マトリクスの 19 作品から始める。

**F-4　Windows 固有の機能（中）**

- [ ] `hwnd`、WM_COPYDATA による Direct SSTP、レジストリ、Win32 の FMO について、項目ごとに「代替を提供」「エミュレーター内だけで提供」「対象外」を台帳に書く。

**F-5　追従の手順（小）**

- [ ] SSP の更新ごとに、更新履歴から台帳と [COMPATIBILITY_CURRENT](COMPATIBILITY_CURRENT_ja-jp.md) へ行を足す手順を文書にする。

### WS-G　FineFMO、IP Messenger／MsgSender、`mcp.exe`

**G-1　FineFMO（中）**

SSP は通常の FMO とは別に、Mutex 名 `FineFMO`、共有メモリ名 `Fine`、0x10000 バイトの領域を作る（[#124](https://github.com/eightman999/Ourin/issues/124) の調査記録）。macOS にこれを読む外部ツールはない。実益が出るのは、エミュレーター上の Windows DLL が FMO を開く場合。

- [ ] `Fine` 領域のレコード形式を調査記録から文書にする。形式が確定しない部分は実装しない。
- [ ] `FmoManager` に `Fine` 用のインスタンスを足す。POSIX 側の名前は既存の `/ourin_fmo` と同じ規則で決める。
- [ ] エミュレーターの `OpenFileMapping`・`OpenMutex` で、`Sakura`・`SakuraUnicode`・`Fine` と対応する Mutex 名を Ourin の領域へ対応付ける。
- [ ] FMO を読む実配布の SAORI・PLUGIN を 1 本選んで確認する。
- [ ] [About_FMO](About_FMO_ja-jp.md) に、Win32 の名前と POSIX の名前の対応を書く。

共有メモリとロックの契約を変える作業なので、[AGENTS.md](../AGENTS.md) の FMO の制約に従い、既存の `/ourin_fmo` の形式は変えない。

**G-2　IP Messenger／MsgSender（大。送受信とも作る）**

SSP 側は SSTP 送信と IP Messenger 送信、利用者の管理、ログ、相手が SSTP に対応しているかの判定を持つ（[#122](https://github.com/eightman999/Ourin/issues/122)）。

- [ ] SSP のヘルプと実画面から、メッセージ送信機能の仕様を文書にする。ゴーストへ届くイベントと Reference を確定する。
- [ ] IP Messenger のプロトコルは[公式の仕様](https://ipmsg.org/)で確認する。既定のポート番号とコマンドは、実装前に仕様で確定する。
- [ ] 受信：メッセージを受けて SSTP またはイベントとして配送する。`SecurityLevel` は external。
- [ ] 送信：利用者の一覧、送信の画面、ログを作る。相手が SSTP に対応しているかの判定も含める。
- [ ] 既定は切。有効にしたときだけ待ち受ける。macOS のローカルネットワークの許可が要る。
- [ ] ループバックと、LAN 上の実機 1 台で試験する。

**G-3　`mcp.exe`（大。SSP 互換＋Ourin 独自）**

SSP は `data/mcp.exe` として MCP サーバーを同梱する。`POST /api/mcp/v1`、`tools/list`、`tools/call` を持つ（[#114](https://github.com/eightman999/Ourin/issues/114)。SSP 2.8.35 時点の調査）。Windows の実行ファイルを動かすのではなく、同じ入口を Ourin が持つ形にする。

- [ ] SSP 2.9.47 の `mcp.exe` が公開するツールの名前、引数、戻り値を調べて文書にする。
- [ ] Ourin に MCP の入口を実装し、各ツールを `SSTPDispatcher` とプロパティへ対応付ける。
- [ ] 待ち受けはループバックだけ。既定は切。外部からの要求として `SecurityLevel` を external にする。
- [ ] SSP と同じツールを先に作り、その後に Ourin 独自のツール（追加栞の選択、互換の診断など）を別の名前空間で足す。独自のツールが SSP 互換のツール名と衝突しないことを試験する。
- [ ] MCP クライアントから `tools/list` と各 `tools/call` を呼ぶ試験を作る。
- [ ] [STUB_COMPLETION_PLAN](STUB_COMPLETION_PLAN_ja-jp.md) 89 行目と [OURIN_MIGRATOR_PLAN](OURIN_MIGRATOR_PLAN_ja-jp.md) 211 行目の「対象外」を更新する。

## 4. 順序

| 段階 | 内容 | 理由 |
|---|---|---|
| 0 | A-1〜A-5、F-1、C-0、C-1、E-1 | 計測、資料、解析拠点。以降の完了条件を確定させる |
| 1 | WS-D、WS-E、B-1〜B-6、C-3 | 原因が特定済みで、既存の仕組みで直せる。C-3 は解析だけで進む |
| 2 | B-7、C-2、C-4、G-1 | 実配布物の収集と突き合わせが要る |
| 3 | C-5、F-2、F-4、G-3 | 段階 0〜2 の台帳と仕様メモに依存する |
| 4 | C-6、F-3、G-2 | 規模が大きい |

段階 0 の A、F-1、C-0 は互いに独立で、並行して進められる。WS-D と WS-E も独立している。

## 5. 決定事項（2026-12-13）

| # | 内容 | 決定 |
|---|---|---|
| 1 | 「偽春菜互換」の対象 | 本体の挙動まで再現する（WS-C） |
| 2 | 偽春菜期の配布物 | phase 35 本体と phase 37.52 差分を利用者が提供済み |
| 3 | 解析環境 | 6fwindows に解析拠点を作る。Ghidra＋JDK、Python・Git・7-Zip、IDR、成果物用のリポジトリ |
| 4 | SSP としての名乗り | ゴーストごとの設定、既定は切（E-a） |
| 5 | SSP 完全互換の完了条件 | 互換台帳に加えて、Windows 版 SSP との突き合わせで差分がないこと |
| 6 | IP Messenger／MsgSender | 送受信とも作る |
| 7 | MCP | SSP と同じツール構成に加えて、Ourin 独自のツールも足す |
| 8 | 旧版へのダウングレード | 保証しない。導入前のバックアップの案内を維持する |

**未決**

- 英語版の計画書は、実装に着手する段階で作る（暫定）。
- v0.3.0 のタグを `a258e42` に付けるか。

## 6. リスク

- **仕様書がない**　偽春菜期は配布物から読み取るしかない。暗号化データの復号と `sakura.exe` の解読が進まない場合、C-4 と C-6 は範囲を狭める。SHIORI/1.0 の本文は未入手。
- **解析結果の扱い**　逆コンパイルの出力と復号したデータを Ourin のリポジトリへ入れない。仕様メモを介して実装する。
- **挙動の基準**　元の本体を動かした記録がないと、C-6 の突き合わせができない。現行の Windows では互換モードと 16 ビット色の設定が要るという報告がある。
- **名乗りの副作用**　SSP として名乗ると、Windows 前提の処理に入るゴーストが出る。既定を切にする理由。
- **台帳の規模**　UKADOC の全項目に状態を付ける作業は、初回に時間がかかる。分野ごとに分けて入れる。
- **外部との通信**　IP Messenger と MCP は待ち受けを増やす。既定を切にし、[THIRD_PARTY_TRUST_MODEL](THIRD_PARTY_TRUST_MODEL_ja-jp.md) に追記する。
- **エミュレーターの範囲**　偽 AI・1.1 の栞と FMO の対応付けは、どちらもエミュレーターの Win32 API を広げる。スレッドを使う DLL は引き続き動かない。

## 7. 出典

- 原典：[SHIORI](http://usada.sakura.vg/contents/shiori.html)、[仕様の索引](http://usada.sakura.vg/contents/specification.html)、[MAKOTO](http://usada.sakura.vg/contents/makoto.html)、[SSTP](http://usada.sakura.vg/contents/sstp.html)、[SERIKO](http://usada.sakura.vg/contents/seriko.html)、[INSTALL](http://usada.sakura.vg/contents/install.html)（2026-12-13 取得、文字化けあり）
- 年表：[Wikipedia「伺か」](https://ja.wikipedia.org/wiki/%E4%BC%BA%E3%81%8B)、[当時の年表の保存版](https://ukagaka.neocities.org/history/niseharuna)
- 偽春菜期：[配布物と現行 Windows での動かし方の記録](https://blog.osakana.net/archives/6406)、[「偽春菜」サポートページ](https://gorry.haun.org/har/)、[非公式シェル仕様書](https://www.ooyashima.net/db/shell.html)、[関連サイトの紹介](https://disc2.s56.xrea.com/user/etc.html)、[伺かの回顧記事](https://blog.lycolia.info/0408)。`m-p.sakura.ne.jp/haruna/list-1.html` は証明書の不一致で未取得
- 配布物：phase 35 本体と phase 37.52 差分（§2 に SHA-256）。リポジトリには置かない
- UKADOC：[FMO と Mutex](https://ssp.shillest.net/ukadoc/manual/spec_fmo_mutex.html)、[SHIORI/3.0](https://ssp.shillest.net/ukadoc/manual/spec_shiori3.html)
- リポジトリ内：[COMPATIBILITY_CURRENT](COMPATIBILITY_CURRENT_ja-jp.md)、[KNOWN_ISSUES](KNOWN_ISSUES_ja-jp.md)、[SHIORI_2X_COMPAT_SPEC](SHIORI_2X_COMPAT_SPEC_ja-jp.md)、[ADDITIONAL_SHIORI](ADDITIONAL_SHIORI_ja-jp.md)、[About_FMO](About_FMO_ja-jp.md)、[AUDITS_TODO](AUDITS_TODO.md)
- Issue：[#109](https://github.com/eightman999/Ourin/issues/109)、[#114](https://github.com/eightman999/Ourin/issues/114)、[#121](https://github.com/eightman999/Ourin/issues/121)、[#122](https://github.com/eightman999/Ourin/issues/122)、[#124](https://github.com/eightman999/Ourin/issues/124)
