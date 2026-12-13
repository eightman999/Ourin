# Ourin /  桜鈴

![Ourin Logo](logo/ourin_512x.png)

Macネイティブの伺かベースウェア

[使い方](docs/USER_GUIDE_ja-jp.md) · [User guide](docs/USER_GUIDE_en-us.md) · [公式サイト](https://furinlab.com/ourin/) · [Wiki](https://github.com/eightman999/Ourin/wiki) · [公開版](https://github.com/eightman999/Ourin/releases/tag/v0.2.0-beta.1)

## ゴーストを動かす / Getting started

まず単体の NAR を Ourin に導入してください。内蔵の YAYA・里々・華和梨（華和梨は macOS 13 以降）を使う作品の多くはそのまま起動できます。開発版では里々から `saori/yaya.dll` を呼ぶ作品にも対応しています。Ourin が同じフォルダの `yaya.txt` と辞書を読み、内蔵の YAYA で SAORI の処理を行います。

**2026年12月13日 開発版**　アプリの「桜鈴の使い方」からオフラインで説明書を開けます。以下は開発版の機能です。公開版 0.2.0 Public Beta 1 の収録範囲はリリースページをご覧ください。

| 必要な機能 | 設定方法と制限 |
| --- | --- |
| 追加の栞 | [macOS 用のエンジン](docs/SHIORI_ENGINE_PLUGINS_ja-jp.md)を作品ごとに指定できます。開発版の追加パッケージ 21 種は Apple Silicon と Intel の両方に対応します。必要な macOS は栞ごとに異なります。 |
| YAYA 製の PLUGIN | 内蔵 YAYA で読み込める場合、DLL の許可は不要です。配布版 DLL を使う場合、`yaya.txt` が指定する `.uka` などの辞書も個別に選べます。 |
| macOS 移植版の PLUGIN | `descript.txt` が `filename,main.dll` でも、同梱の `main.dylib` を優先します。Windows DLL の許可を取り消しても移植版は動作します。 |
| Windows 用の栞・PLUGIN・SAORI | [実験用のヘルパー](engines/windows-dll/README.md)同梱時に、設定の「Windows DLL」から用途とファイルを選んで許可し、再起動します。実行は既定で無効です。 |
| Windows 版 MailBox | 専用データベースの保存をオンにして仮想 DB 名に `mailBox.db` と入力します。伝言と既読状態を元の DB と分けて保存します。 |
| 確認画面・外部 DLL | `MessageBox`、`TaskDialog`、`TaskDialogIndirect` の標準ボタンを Mac の確認画面で選べます。DLL に収録された日本語、補足文、脚注も表示できます。同じフォルダかその下の同じ CPU 向けの依存 DLL を個別に選べます。未バインドの RVA 形式の遅延インポートは、許可した DLL と対応する API に限り、起動前に解決します。 |
| .NET | 限定的な CIL インタープリターで単純な静的 `Request` を扱います。Windows Forms・WPF の `MessageBox.Show` と Visual Basic の `Interaction.MsgBox` の一部は、表示を別途許可できます。同じ CPU 向けの署名なしの補助 DLL を個別に許可すると、公開静的メソッドの一部を呼び出せます。独自のフォーム、XAML 画面、P/Invoke は対象外です。 |

発話通知を受け取る PLUGIN にはゴーストの台本や「話しかける」の入力文が渡ります。パスワード欄への応答は通知から除外します。外部サービスを使う場合は、送信先と料金を確認してください。

別プロセスでの実行でも DLL の応答が Ourin 上の操作につながります。信頼できる配布物だけを選び、更新したファイルは再確認してください。Windows の全 API やすべての作品の動作は保証していません。

Install the standalone NAR first. Ourin includes YAYA, SATORI and, on macOS 13 or later, KAWARI. The development build also routes SATORI calls to a bundled YAYA dictionary through SAORI. No Windows setup is needed for this path.

With the optional helper, approved x86 and x64 modules can run without Wine. It supports selected message boxes, individually approved native dependencies in the same folder or a subfolder and a limited set of .NET methods. Standard buttons in `TaskDialog` and `TaskDialogIndirect` are supported, including prompts stored in the DLL’s string table, extra text and footers. The helper resolves supported native delay imports before startup. For IL-only .NET modules, you can separately approve unsigned libraries with matching identities for calls to selected public static methods. Selected Windows Forms and WPF `MessageBox.Show` calls and Visual Basic `Interaction.MsgBox` calls require separate permission. Custom windows and XAML views are unsupported. Read the [English guide](docs/USER_GUIDE_en-us.md) for the limits, permissions and save locations. These development features may differ from the public beta.

Ourin prefers a bundled `main.dylib` even when the plugin lists `main.dll`. Revoking Windows DLL access leaves the macOS port active. Plugins subscribed to speech events can receive ghost scripts and text you type to a ghost. Password field responses are excluded. Check where a plugin sends data and what the service may charge.

### SSP 2.9.47 の対応範囲 / SSP 2.9.47 compatibility

[SSP の更新履歴](https://changelog.de10.moe/entry/2026/12/13/083606)に合わせ、開発版で起動時にゴーストを選べるようにしました。吸着距離、位置の保存、予定の通知時間は「詳細設定」で変更できます。読み上げ先は既定で macOS 標準です。ローカルの音声合成サーバーを選ぶと読み上げ文がそのサーバーに渡ります。[操作方法](docs/USER_GUIDE_ja-jp.md)と[通信イベントなどの検証範囲](docs/COMPATIBILITY_CURRENT_ja-jp.md)をご覧ください。

The development build adds a startup picker, snap and calendar settings, and transfer details with `--info`. macOS handles speech by default. If you opt in to a local speech server, it receives the text to read aloud. See the [English guide](docs/USER_GUIDE_en-us.md) for setup and limitations.

### ロスト・ユー・サムウェア / Lost You Somewhere

[作者ブログ](https://earlduant.blog.fc2.com/)の配布案内から単体の `Lost_You_Somewhere.nar` を入手し、Ourin で開きます。開発版では内蔵の里々と YAYA、専用バルーンの通常版と Large 版を使えます。Windows DLL の許可は不要です。

初回の会話後に M キーを押すか、ルストリカの手をダブルクリックするとメニューが開きます。手の上での長押し、なでる操作、ホイールのクリック、下に 2 目盛り回す操作でも反応を確認しました。追加シェル `white` と `unlax` も確認しました。[使い方](docs/USER_GUIDE_ja-jp.md)と[確認した範囲](docs/COMPATIBILITY_CURRENT_ja-jp.md)をご覧ください。

Get the standalone NAR through [the author's blog](https://earlduant.blog.fc2.com/). The development build uses the built-in SATORI and YAYA engines and installs both balloons. No Windows DLL approval is needed. After the introduction, press M or double-click the character’s hand to open the menu. To interact with her hand, hold the left button for at least half a second and release it, move the pointer back and forth, click the middle button, or scroll down two notches. We also tested the `white` and `unlax` shells. See the [first-run instructions](docs/USER_GUIDE_en-us.md).

### Crave The Grave（ハイネ / Haine）v1.5.3

開発版では、[専用の栞をローカルでビルド](engines/haine/README.md)して `haine.plugin` を導入し、[作者配布の Haine.nar](https://github.com/apxxxxxxe/Haine/releases/tag/v1.5.3) を開きます。Windows DLL の許可は不要です。初回の会話は吹き出しをクリックして進め、ハイネの頭をダブルクリックすると「話の続き」を選べます。[導入手順](docs/USER_GUIDE_ja-jp.md#crave-the-grave-haine) · [確認した範囲](docs/COMPATIBILITY_CURRENT_ja-jp.md)

In the development build, install the locally built `haine.plugin` before opening [Haine.nar v1.5.3](https://github.com/apxxxxxxe/Haine/releases/tag/v1.5.3). Leave Windows DLL support off. Click the balloon to advance the introduction, then double-click Haine’s head and choose **話の続き** to continue. See the [build and installation steps](docs/USER_GUIDE_en-us.md#crave-the-grave-haine).

## 同名のゴーストを区別する / Selecting a ghost by UUID

開発版では `--ghost` に名前や [UKADOC の UUID](https://ukatech.shillest.net/ukadoc-spec/list_propertysystem.html#uuid) を指定できます。SSTP での宛先指定と一覧取得は [SSTP ガイド](docs/SSTP_DISPATCHER_GUIDE_ja-jp.md)をご覧ください。

The development build accepts a name or UUID with `--ghost`. The [SSTP guide](docs/SSTP_DISPATCHER_GUIDE_en-us.md) covers addressing a running ghost and listing installed packages.

## 全体構造

Ourinは、伺かのベースウェアとして次の層を分離して実装しています。

```text
Ghost / Shell / Balloon
          │
GhostManager ── GhostShioriRuntime ──┬─ YayaAdapter ── yaya_core
          │                           ├─ SatoriAdapter ── satori_core
          │                           └─ Native SHIORI ── ShioriLoader
          │
     SHIORI 3.0 / SSTP / Web / XPC
          │
       SAORI / PLUGIN（SaoriHost）
```

SHIORIの要求・応答は`GhostShioriRuntime`に集約し、ベースウェアのイベント配送とSSTPブリッジは実装言語に依存しません。YAYAは既存の`yaya_core`を継続利用し、里々は`SatoriAdapter`経由で独立した`satori_core`へ接続します。SAORIはukatech/csaoriの境界（入力の文字コード、戻り値、モジュールのロード・アンロード）に合わせて`SaoriHost`へ整理します。

仕様上の基準は [UKADOC SHIORI/3.0](https://ukatech.shillest.net/ukadoc-spec/spec_shiori3.html)、[SSTP](https://ukatech.shillest.net/ukadoc-spec/spec_sstp.html)、[AYAYA](https://emily.shillest.net/ayaya/) です。対応する栞と確認済みの範囲は [互換性照合](docs/COMPATIBILITY_CURRENT_ja-jp.md) を参照してください。


## ローカル MCP

`ourin-mcp` はローカルの stdio サーバです。桜スクリプトの表示テキスト確認、指定フォルダ内の NAR のマニフェスト確認、稼働中の Ourin の状態取得に使えます。セットアップは [MCP の説明](ukadoc-mcp/README.md) を参照してください。

---

## 📄 License / ライセンス

[![Source code: Apache-2.0](https://img.shields.io/badge/source-Apache--2.0-blue.svg)](LICENSES/Apache-2.0.txt)
[![Documentation: CC BY-SA 4.0](https://img.shields.io/badge/docs-CC%20BY--SA%204.0-lightgrey.svg)](https://creativecommons.org/licenses/by-sa/4.0/)

- Original Ourin source code: [Apache License 2.0](LICENSES/Apache-2.0.txt)
- Original project documentation: [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)
- Ourin独自ソースコード: [Apache License 2.0](LICENSES/Apache-2.0.txt)
- Ourin独自ドキュメント: [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/deed.ja)

Third-party components and bundled content retain their original licenses.
第三者コンポーネントおよび同梱コンテンツは、元のライセンスを維持します。

### 📦 Components and Exceptions / コンポーネント別ライセンス

- Integrated YAYA Core: BSD-3-Clause ([YAYA-shiori/yaya-shiori](https://github.com/YAYA-shiori/yaya-shiori) に準拠)
  同梱 YAYA Core: BSD-3-Clause（上流ライセンスと改変部分の表示を維持）
- Satori runtime: BSD-2-Clause ([ukatech/satoriya-shiori](https://github.com/ukatech/satoriya-shiori) を参照）
  里々ランタイムは固定版SATORIを`satori_core` helperとして同梱します。
- SAORI host boundary: modified BSD + ukagaka exception ([ukatech/csaori](https://github.com/ukatech/csaori) に準拠)
  SAORIホストの実装・互換性監査ではcsaoriの入力/出力構造と文字コード規則を基準にします。
- Default ghost (Sakura, Rinne, Bell): same license as Ourin; art is AI-generated  
  既定ゴースト（さくら・りんね・ベル）: Ourin本体と同じライセンス。立ち絵は画像生成AIで作成
- Migrator (DevTools): uses **Ghidra** (Apache 2.0) as an external tool — not bundled  
  Migrator（DevTools）: **Ghidra**（Apache 2.0）を外部ツールとして利用（同梱なし）

For the full texts, open the app and navigate to About → "ライセンスを表示…".
各文面はアプリ内の About → 「ライセンスを表示…」から参照できます。

The detailed scope and precedence rules are documented in [LICENSE](LICENSE).
適用範囲と優先順位の詳細は [LICENSE](LICENSE) を参照してください。

---

## 🚀 開発環境のセットアップ / Development Setup

### 必要な環境 / Requirements

- **macOS**: 13.0 (Ventura) 以上 / macOS 13.0 (Ventura) or later
- **Xcode**: 16.4 以上 / Xcode 16.4 or later
- **CMake**: 3.20 以上 / CMake 3.20 or later
- **Homebrew**: パッケージ管理用 / For package management

### 依存関係のインストール / Installing Dependencies

#### 1. Homebrew経由でのインストール / Install via Homebrew

```bash
# CMakeとnlohmann-jsonライブラリをインストール
# Install CMake and nlohmann-json library
brew install cmake nlohmann-json
```

#### 2. Xcode Command Line Toolsの確認 / Verify Xcode Command Line Tools

```bash
xcode-select --install
```

### ビルド手順 / Build Instructions

#### メインアプリケーション / Main Application

```bash
# Xcodeプロジェクトを開く / Open Xcode project
open Ourin.xcodeproj

# またはコマンドラインでビルド / Or build from command line
xcodebuild -project Ourin.xcodeproj -scheme Ourin build
```

#### Windows DLL ヘルパー付きのローカルビルド / Local build with the optional helper

```sh
cargo fetch --locked --manifest-path engines/windows-dll/portable/Cargo.toml
xcodebuild -project Ourin.xcodeproj -scheme Ourin -configuration Debug OURIN_BUILD_DLL_EMULATOR=YES build
```

Rust、CMake、libclang などの要件と、Unicorn を含む場合のライセンスについては[ビルドと検証](engines/windows-dll/README.md#開発者向けのビルドと検証)を確認してください。The helper is an optional build component. Check its licensing and source requirements before redistribution.

#### 栞を起動せずにシェルを確認する / Inspect a shell offline

[SSP の起動オプション](https://ukatech.shillest.net/ukadoc-ssp/option.html)の一部に対応しています。次の例では、ゴーストのフォルダと新しい出力先を指定し、各サーフェスの大きさで PNG を作成します。既存ファイルは上書きしません。

Run the development build from a terminal and supply a ghost directory and a fresh output directory. Each PNG uses the bounds of the selected surface. This command leaves existing files intact and loads no SHIORI.

```sh
./Ourin.app/Contents/MacOS/Ourin --offline-dump ./ghost/example \
  --dump-surface-list '0,surface1,10-15,!12' --dump-output-dir ./preview
```

[オプションと制限 / Options and limits](https://github.com/eightman999/Ourin/wiki/DevTools) · [互換性の確認結果](docs/COMPATIBILITY_CURRENT_ja-jp.md)

#### YAYA Coreのビルド / Building YAYA Core

YAYA Core（C++製のYAYAインタープリター）は自動的にビルドされますが、
手動でビルドする場合は以下のコマンドを実行してください。

The YAYA Core (C++ YAYA interpreter) is built automatically, but you can build it manually:

```bash
cd yaya_core
./build.sh
```

詳細については `yaya_core/README.md` を参照してください。
For details, see `yaya_core/README.md`.

#### 里々 Core / Satori Core

`satori_core`は固定版SATORIをUniversal 2でビルドし、`SatoriAdapter`とUTF-8 JSON Linesで通信します。手動ビルドは`cd satori_core && ./build.sh`です。上流のtag/commit、ライセンス、ローカルpatchは`satori_core/UPSTREAM.md`と`PATCHES.md`に記録しています。

### テストの実行 / Running Tests

```bash
# すべてのテストを実行 / Run all tests
xcodebuild -project Ourin.xcodeproj -scheme Ourin test

# 特定のテストのみ実行 / Run specific test
xcodebuild -project Ourin.xcodeproj -scheme Ourin \
  -only-testing:OurinTests/TestClassName/testMethodName test
```

---

## 📚 依存関係について / About Dependencies

### メインアプリケーション / Main Application

Ourinのメインアプリケーションは**外部依存関係を持ちません**。
Appleのシステムフレームワーク（Foundation、AppKit、SwiftUIなど）のみを使用しています。

The main Ourin application has **no external dependencies**.
It only uses Apple's system frameworks (Foundation, AppKit, SwiftUI, etc.).

### YAYA Core

YAYA CoreはC++で実装されており、以下の依存関係があります：

YAYA Core is implemented in C++ and has the following dependencies:

- **nlohmann/json** (3.12.0+): JSONパーサー（IPC通信用） / JSON parser (for IPC communication)
- **バンドル済みコード / Bundled code**: MD5、SHA-1、CRC32実装（YAYA互換性のため） / MD5, SHA-1, CRC32 implementations (for YAYA compatibility)

詳細については [`docs/DEPENDENCIES_ja-jp.md`](docs/DEPENDENCIES_ja-jp.md) を参照してください。
For details, see [`docs/DEPENDENCIES_en-us.md`](docs/DEPENDENCIES_en-us.md).

### Satori / SAORI

里々の仕様・実装参照は[ukatech/satoriya-shiori](https://github.com/ukatech/satoriya-shiori)を、SAORI/PLUGINのホスト境界は[ukatech/csaori](https://github.com/ukatech/csaori)を一次参照とします。上流コードを取り込む場合は、リビジョンとライセンスファイルを同時に固定します。

### Migrator (DevTools) / Ghidra

Ourin Migrator は SSP 互換 Windows DLL/EXE の解析に **Ghidra** を使用します。
Ghidra は同梱されず、ユーザーが別途インストールした `analyzeHeadless` を外部プロセスとして呼び出します。

The Ourin Migrator uses **Ghidra** to analyze SSP-compatible Windows DLLs/EXEs.
Ghidra is not bundled; Ourin invokes the user-installed `analyzeHeadless` as a separate process.

- **Ghidra**: Apache License 2.0（NSA） / Apache License 2.0 (NSA)
- 公式サイト / Official: https://ghidra-sre.org/

通常起動時は Ghidra や Java に依存しません（DevTools の Migrator 機能を使用する場合のみ）。
Normal operation does not depend on Ghidra or Java (only when using the DevTools Migrator feature).

---

## 🔌 外部 SSTP と Claude Code 連携 / External SSTP & Claude Code Integration

### 受信口 / Endpoints

| 経路 / Transport | 既定 / Default | 宛先 / Address |
|---|---|---|
| HTTP SSTP | 無効 / off | `POST http://127.0.0.1:9801/api/sstp/v1`（本文は生の SSTP / raw SSTP body） |
| 生 SSTP / raw TCP | 無効 / off | `127.0.0.1:9801`（同一ポートで多重化 / multiplexed） |
| Distributed IPC | 有効 / on | 通知 `jp.ourin.sstp.request`（`id`, `request`）→ `jp.ourin.sstp.response`（`id`, `response`） |
| XPC | 有効 / on | mach service `jp.ourin.sstp` |

- HTTP／TCP は設定の `OurinExternalSSTPAllowHTTP` / `OurinExternalSSTPAllowTCP` で有効化し、Ourin を再起動する。待受は `127.0.0.1` のみ。
  Enable with these preference keys and restart Ourin; listeners bind to `127.0.0.1` only.
- 設定は `~/Library/Preferences/furin-lab.Ourin.plist` から読まれる。`defaults write furin-lab.Ourin …` はコンテナ側の plist に書くことがあるため、フルパスを指定する。
  Ourin reads `~/Library/Preferences/furin-lab.Ourin.plist`; `defaults write furin-lab.Ourin …` may write the container plist instead, so pass the full path:
  ```bash
  defaults write "$HOME/Library/Preferences/furin-lab.Ourin.plist" OurinExternalSSTPAllowHTTP -bool true
  ```
- `Origin` ヘッダ付きの HTTP 要求はブラウザ由来として `SecurityLevel: external` になり、外部セキュリティレベルを許可していなければ `420 Refuse`。ローカルのツールは `Origin` を付けずに送る。
  Requests with an `Origin` header are treated as browser-originated (`external`) and refused with `420` unless external security level is allowed; local tools should omit `Origin`.

### Claude Code からの実況 / Narration from Claude Code

Claude Code の mod（`ghost-narrator`、リポジトリ外）は作業の出来事を次の形で送る。SSP 互換の `SEND` なので SSP でも動く。
The Claude Code mod `ghost-narrator` (outside this repository) sends work events as SSP-compatible `SEND` requests:

```
SEND SSTP/1.4
Sender: Claude Code
Charset: UTF-8
Event: OnClaudeCode
Reference0: <kind>
Reference1: <detail>
Script: <fallback script>\e
```

- `Reference0`: `start` / `prompt` / `edit` / `run` / `pass` / `fail` / `denied` / `done` / `aborted` / `say`
- `Reference1`: コマンド・ファイル名などの詳細 / detail such as the command or file name
- ゴーストが `OnClaudeCode` を処理すればその台詞、処理しなければ `Script` を再生する。ゴースト辞書で `Reference0` ごとに反応を書ける。
  If the ghost handles `OnClaudeCode` its own script plays; otherwise the `Script` fallback plays.
- デスクトップアプリの Claude Code では、`done` / `fail` / `denied` / `aborted` の台詞にセッションへ戻る選択肢が付く。
  In the Claude desktop app, `done` / `fail` / `denied` / `aborted` lines carry a choice that jumps back to the session:
  `\q[セッションを開く,script:\![open,browser,claude://code/continue?session=local_…]]`

### 互換性の修正 / Compatibility fixes

- オフセット付き element／overlay が上下鏡映される問題（顔パーツが下半身に出る）を修正 / Offset element/overlay parts were mirrored vertically.
- HTTP SSTP が CRLF ヘッダを分割できず常に `411` を返していた問題、および `SecurityOrigin` 挿入で最終ヘッダが連結される問題を修正 / HTTP SSTP always returned `411`; injected security headers were concatenated onto the last header.
- 保存位置が画面外でも復元していた問題を修正（可視領域へクランプ）/ Saved window positions are clamped into the visible screen.
- `\![move]` を UKADOC どおりの座標系に変更（`--base` 既定は `screen`＝モニタ左上原点、+Y は下向き、`--move-offset` は移動窓上の点）/ `\![move]` now follows UKADOC coordinates.
- `EXECUTE GetName`・`currentghost.*` が起動中のゴースト（descript.txt の `name`）を返すよう修正 / `GetName` and `currentghost.*` now reflect the running ghost.

---

## 📖 ドキュメント / Documentation

- [CLAUDE.md](CLAUDE.md) - Claude Codeのための開発ガイド / Development guide for Claude Code
- [docs/](docs/) - 技術仕様書とプロトコルドキュメント / Technical specifications and protocol documentation
- [yaya_core/README.md](yaya_core/README.md) - YAYA Coreの詳細ドキュメント / YAYA Core detailed documentation

---

## 🔒 セキュリティについて / Security

セキュリティに関する懸念事項や脆弱性を発見した場合は、
公開のissueではなく、直接開発者にご連絡ください。

If you discover any security concerns or vulnerabilities,
please contact the developers directly rather than opening a public issue.

📧 [eight@eightman999.com](mailto:eight@eightman999.com)
