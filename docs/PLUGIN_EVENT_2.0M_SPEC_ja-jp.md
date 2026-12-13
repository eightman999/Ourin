
# PLUGIN Event — **2.0M（macOS）** 仕様書（UKADOC互換）
**Status:** Draft / Ourin (macOS, arm64 / x86_64)
**Updated:** 2026-12-13 (JST)
**互換方針:** UKADOC「PLUGIN Eventリスト」のイベント **ID・意味・Reference順**を踏襲し、**OS 依存値のみ macOS ネイティブ**へ置換。  
**文字コード**　最初は `descript.txt` の `charset`、以後は `version` 応答の `Charset` に従う。指定がない場合は Shift_JIS。
**改行**　ヘッダー行を CRLF で区切り、最後に空行を置く。

---

## 目次
- [1. 本仕様の目的](#1-本仕様の目的)
- [2. 通信・符号化・改行](#2-通信符号化改行)
- [3. macOS置換（M‑Diff）](#3-macos置換m-diff)
- [4. イベント一覧（完全）](#4-イベント一覧完全)
  - [4.1 version](#41-version)
  - [4.2 installedplugin [NOTIFY]](#42-installedplugin-notify)
  - [4.3 installedghostname [NOTIFY]](#43-installedghostname-notify)
  - [4.4 installedballoonname [NOTIFY]](#44-installedballoonname-notify)
  - [4.5 ghostpathlist [NOTIFY]](#45-ghostpathlist-notify)
  - [4.6 balloonpathlist [NOTIFY]](#46-balloonpathlist-notify)
  - [4.7 headlinepathlist [NOTIFY]](#47-headlinepathlist-notify)
  - [4.8 pluginpathlist [NOTIFY]](#48-pluginpathlist-notify)
  - [4.9 OnSecondChange](#49-onsecondchange)
  - [4.10 OnOtherGhostTalk](#410-onotherghosttalk)
  - [4.11 OnGhostBoot](#411-onghostboot)
  - [4.12 OnGhostExit [NOTIFY]](#412-onghostexit-notify)
  - [4.13 OnGhostInfoUpdate [NOTIFY]](#413-onghostinfoupdate-notify)
  - [4.14 OnMenuExec](#414-onmenuexec)
  - [4.15 OnInstallComplete](#415-oninstallcomplete)
  - [4.16 OnChoiceSelect(Ex)/OnAnchorSelect(Ex)/\q 任意名](#416-onchoiceselectexonanchorselectexq-任意名)
  - [4.17 ![raiseplugin] / ![notifyplugin] 任意名](#417-raiseplugin--notifyplugin-任意名)
- [5. セキュリティとサンドボックス](#5-セキュリティとサンドボックス)
- [6. スレッド/順序/タイムアウト](#6-スレッド順序タイムアウト)
- [7. 例: フレーム](#7-例-フレーム)
- [8. 付録: 用語](#8-付録-用語)

---

## 1. 本仕様の目的
- Windows 前提の要素（`HWND`/パス等）を **macOS ネイティブ値**へ置換しつつ、UKADOC に沿ってイベントを通知する。

## 2. 通信・符号化・改行
- リクエスト/レスポンスの書式は PLUGIN/2.0 に準拠。  
- プラグインが UTF-8 で応答する場合は `Charset: UTF-8` を明記する。
- ヘッダーの末尾は `\r\n\r\n`。ホストからの要求は `Sender` を空欄にするか省略する。ゴーストから呼んだ場合はゴースト名を入れる。

## 3. macOS置換（M‑Diff）
- **ウィンドウ識別**：`HWND` は **`CGWindowID`（32bit, Window Server のウィンドウ番号）**に置換。アプリ内の `NSWindow.windowNumber`（window server 番号）から変換可。  
  - 列挙や他プロセス窓の照会は `CGWindowListCopyWindowInfo` と `kCGWindowNumber` を用いる。  
- **パス**：Windows 形式は **POSIX/`file://` URL** に置換。相対はゴースト/プラグインの基点から解決。  
- **通知種別**：UKADOC で `[NOTIFY]` 明記のものは常に NOTIFY、無印は状況に応じ GET/NOTIFY を踏襲。

---

## 4. イベント一覧（完全）

### 4.1 `version`
- **タイミング**：プラグインのロード直後。  
- **応答**：`Value` にバージョン文字列、任意で `Charset: <encoding>` を付加（以降の通信に適用）。  
- **M‑Diff**　応答で文字コードを省略すると、その後の要求は Shift_JIS になる。

### 4.2 `installedplugin` **[NOTIFY]**
- **意味**：インストール済プラグインの列挙。  
- **Ref***：バイト値1区切りで「プラグイン名,プラグインID」。  
- **M‑Diff**：なし（語彙互換）。

### 4.3 `installedghostname` **[NOTIFY]**
- **意味**：インストール済ゴースト名の列挙。  
- **Ref0/1/2**：各種名のバイト1区切りリスト。  
- **M‑Diff**：なし。

### 4.4 `installedballoonname` **[NOTIFY]**
- **Ref0**：バルーン名のバイト1区切りリスト。

### 4.5 `ghostpathlist` **[NOTIFY]**
- **Ref***：読み込んでいる **ゴーストフォルダのフルパス**。  
- **M‑Diff**：**POSIX 絶対パス**または `file://` URL。

### 4.6 `balloonpathlist` **[NOTIFY]**
- **Ref0**：読み込んでいる **バルーンフォルダのフルパス**（POSIX/`file://`）。

### 4.7 `headlinepathlist` **[NOTIFY]**
- **Ref***：読み込んでいる **ヘッドラインフォルダのフルパス**。

### 4.8 `pluginpathlist` **[NOTIFY]**
- **Ref***：読み込んでいる **プラグインフォルダのフルパス**。

### 4.9 `OnSecondChange`
- **意味**：秒間隔の通知。  
- **間隔**：`descript.txt` の `secondchangeinterval` に従う。  
- **M‑Diff**：タイマーは `DispatchSourceTimer` 等で実装。

### 4.10 `OnOtherGhostTalk`

`descript.txt` の `otherghosttalk,before` で発話直前、`after` / `true` / `1` で発話直後の通知を受け取る。省略、`false`、`0` では通知しない。
開発版は空の項目も含めて Ref0〜5 を送る。発話を中断した場合は、直後の通知の Ref2 に `break` が入る。通常の発話には `owned` を付けない。パスワード入力への応答は転送しない。

入力欄で「こんにちは」と送った例では、Ref3 が `OnCommunicate`、Ref5 が `user`、バイト値 1、`こんにちは` を順に連結した値になる。プラグインが会話や入力内容を外部へ送信する場合は、利用者に送信先と目的を明示する。

- **Ref0**：ゴースト名。  
- **Ref1**：本体側名。  
- **Ref2**：原因列挙（`break/communicate/sstp-send/owned/remote/notranslate/plugin-script/plugin-event` のカンマ区切り）。  
- **Ref3**：話したイベントID。  
- **Ref4**：話した内容のスクリプト。  
- **Ref5**：バイト1区切りで、ゴーストへ渡された Reference 群。  
- **M‑Diff**：なし。

### 4.11 `OnGhostBoot`
- **Ref0**：**起動したゴーストの各キャラクタウィンドウの `CGWindowID` 列**（未構築は `0`）。  
- **Ref1..4**：ゴースト名／現在シェル名／ゴーストID（Owned SSTP 同等）／フルパス（POSIX）。

### 4.12 `OnGhostExit` **[NOTIFY]**
- **Ref0**：終了したゴーストの **`CGWindowID` 列**。  
- **Ref1..4**：ゴースト名／現在シェル名／ID／フルパス（POSIX）。

### 4.13 `OnGhostInfoUpdate` **[NOTIFY]**
- **Ref0**：変更があったゴーストの **`CGWindowID` 列**。  
- **Ref1..4**：同上。

### 4.14 `OnMenuExec`
- **意味**：オーナードローメニューからプラグインが実行された。  
- **Ref0**：呼び出し元ゴーストの **`CGWindowID` 列**。  
- **Ref1..4**：ゴースト名／シェル名／ID／フルパス（POSIX）。

### 4.15 `OnInstallComplete`
- **Ref0**：インストールタイプ（バイト1区切り）。  
- **Ref1**：インストールされたものの名前（バイト1区切り）。  
- **Ref2**：インストールされたものの **フルパス**（POSIX）。

### 4.16 `OnChoiceSelect(Ex)` / `OnAnchorSelect(Ex)` / `\q` 等に指定された任意名
- **意味**：選択肢/アンカー選択時の **SHIORI Event 横流し**。  
- **Ref***：発生した SHIORI Event の Reference 群（そのまま）。

### 4.17 `\![raiseplugin]` / `\![notifyplugin]` に指定された任意名
- **意味**：当該コマンドの実行でプラグインに通知（`notifyplugin` は [NOTIFY]）。  
- **Ref***：指定された任意引数。

---

## 5. セキュリティとサンドボックス
- フルパスはユーザ領域の **Application Support/Ourin** を既定。サンドボックス時はコンテナ配下へ。  
- 外部入力のパスは `file://` に正規化し、必要時 **security‑scoped URL** を使用。

## 6. スレッド/順序/タイムアウト
- Ourin は **プラグイン単位で直列配送**（同一プラグインの同時呼び出しなし）。  
- 既定 **タイムアウト 3 秒**（推奨値）。応答無では次イベントへ。  
- [NOTIFY] へのスクリプト返却は **無視**（UKADOC準拠）。

## 7. 例: フレーム

以下はウィンドウ 1 枚の例。複数枚の ID はバイト値 1 で区切る。

```
GET PLUGIN/2.0
ID: OnGhostBoot
Charset: UTF-8
Reference0: 12345
Reference1: 里々さん
Reference2: default.shell
Reference3: ourin-ghost-uuid
Reference4: /Example/Ourin/ghost/sample/

###

PLUGIN/2.0 200 OK
Value: OK
```

## 8. 付録: 用語
- **CGWindowID**：Window Server のウィンドウ番号（`NSWindow.windowNumber` から取得可、列挙は CGWindowList）。  
- **POSIX パス**：macOS の絶対パス。必要に応じ `file://` URL で表現。

---

## 実装状況（Implementation Status）

**更新日:** 2025-10-20

### Ourin におけるプラグインイベント実装

- [x] **基本構造**: `PluginEventDispatcher.swift` にてイベント配信の基盤を実装済み
- [x] **フレーム処理**: `PluginFrame.swift` にてリクエスト/レスポンスのフレーム構造を実装済み
- [x] **エンコーディング正規化**: `PluginEncodingNormalizer.swift` にて文字コード処理を実装済み
- [x] **パス正規化**: `PathNormalizer.swift` にて macOS パス処理を実装済み
- [x] **ウィンドウ ID マッピング**: `WindowIDMapper.swift` にて CGWindowID 処理を実装済み
- [ ] **完全なイベント実装**: 全てのプラグインイベントの完全実装は未達成

### 実装済みの機能

1. **プラグインイベントディスパッチャ**
   - イベントの配信基盤
   - 登録されたプラグインへのイベント転送
   - エラーハンドリング

2. **フレーム処理**
   - PLUGIN/2.0 プロトコルのリクエスト/レスポンス構造
   - ID, Reference*, Script, ScriptOption の処理
   - LF/CRLF 改行の受理

3. **文字コード処理**
   - プラグインごとの文字コードの決定
   - Shift_JIS/CP932 の自動検出と変換
   - `Charset` ヘッダの処理

4. **macOS 固有処理**
   - POSIX パス正規化
   - `file://` URL 処理
   - CGWindowID によるウィンドウ識別

5. **リスト区切り処理**
   - `ListDelimiter.swift` による配列データの処理

### 実装済みのイベント

> 更新 2026-06-15: 旧版は全イベント「未実装」と誤記していた。実態は `PluginEventDispatcher.swift` に
> 主要イベントが実装済み。以下を実コードに合わせて訂正。

- [x] `version`: 実装済み（応答 Value/Charset を交渉しプラグイン毎に保持）
- [x] `installedplugin` [NOTIFY]: 実装済み（`ListDelimiter.join` で結合）
- [x] `installedghostname` [NOTIFY]: 実装済み（`sendFrame` 経由の NOTIFY）
- [x] `installedballoonname` [NOTIFY]: 実装済み（`sendFrame` 経由の NOTIFY）
- [x] `ghostpathlist` [NOTIFY]: 実装済み（`sendFrame` 経由の NOTIFY）
- [x] `balloonpathlist` [NOTIFY]: 実装済み（`sendFrame` 経由の NOTIFY）
- [x] `headlinepathlist` [NOTIFY]: 実装済み（`sendFrame` 経由の NOTIFY）
- [x] `pluginpathlist` [NOTIFY]: 実装済み（`sendFrame` 経由の NOTIFY）
- [x] `OnSecondChange`: 実装済み（`onSecondChange` + タイマー）
- [x] `OnOtherGhostTalk`: 実装済み（Ref5 は 0x01 区切り単一 Reference）
- [x] `OnGhostBoot`: 実装済み（`onGhostBoot`）
- [x] `OnGhostExit` [NOTIFY]: 実装済み（`onGhostExit`）
- [x] `OnGhostInfoUpdate` [NOTIFY]: 実装済み（`onGhostInfoUpdate`）
- [x] `OnMenuExec`: 実装済み（`onMenuExec`）
- [x] `OnInstallComplete`: 実装済み（`onInstallComplete`）
- [x] `OnChoiceSelect(Ex)`: 実装済み（plugin response 由来 choice の one-shot hook で横流し）
- [x] `OnAnchorSelect(Ex)`: 実装済み（plugin response 由来 anchor の one-shot hook で横流し）
- [x] `![raiseplugin]`/`![notifyplugin]`: 実装済み（`OurinPluginEventBridge.swift` 経由で transport 処理）

### 実装ファイル

- `Ourin/PluginEvent/PluginEventDispatcher.swift`: イベント配信
- `Ourin/PluginEvent/PluginFrame.swift`: フレーム構造
- `Ourin/PluginEvent/PluginEncodingNormalizer.swift`: 文字コード処理
- `Ourin/PluginEvent/OurinPluginEventBridge.swift`: `raiseplugin`/`notifyplugin` 応答 transport（Script/Event/Reference/Target）
- `Ourin/PluginEvent/PathNormalizer.swift`: パス正規化
- `Ourin/PluginEvent/WindowIDMapper.swift`: ウィンドウ ID 処理
- `Ourin/PluginEvent/ListDelimiter.swift`: リスト区切り処理

### 未実装の機能

1. **全てのイベントハンドラ**
   - 現在は基盤のみ実装
   - 個別イベントの実装が必要

2. **完全な PLUGIN/2.0M プロトコル**
   - リクエスト/レスポンスの完全処理
   - 全てのヘッダオプションの実装

3. **プラグインとの実際の通信**
   - PluginRegistry との連携強化
   - イベント発火のトリガー実装

### macOS 差分の実装状況

- [x] **HWND → CGWindowID**: `WindowIDMapper` にて実装済み
- [x] **Windows パス → POSIX パス**: `PathNormalizer` にて実装済み
- [x] **文字コード正規化**　UTF-8 と Shift_JIS / CP932 に対応。
- [ ] **完全なウィンドウ列挙**: CGWindowList の活用は部分実装

---

## 変更履歴
- 2025-10-20: 実装状況セクションを追加
- 2025-07-27 (JST): 初版
