# Windows DLL を Wine なしで使う（実験版）

まずゴーストをそのまま起動してください。YAYA・里々や macOS 13 以降の華和梨は、通常は辞書と内蔵エンジンで動きます。追加の [macOS 用栞](../../docs/SHIORI_ENGINE_PLUGINS_ja-jp.md) も選べます。これらの利用に Windows DLL の実行許可は不要です。

Windows 版が必要なときは、`ourin-dll-emulator` を同梱した Ourin で x86・x64 の DLL や一部の .NET DLL を別プロセスで実行できます。Apple Silicon 上で Wine、Rosetta 2、Windows 本体を使わずに動きます。対応する入口は [栞（SHIORI）・PLUGIN・SAORI 共通の DLL 仕様](https://ukatech.shillest.net/ukadoc-spec/spec_dll.html)、[PLUGIN/2.0](https://ukatech.shillest.net/ukadoc-spec/spec_plugin.html) を参照してください。[確認済みの範囲](../../docs/COMPATIBILITY_CURRENT_ja-jp.md)も掲載しています。

`dnproxy.ini` と C#・VB のソースがある作品、Rosalind の `Ghost.csx`、Kanahebi の Python スクリプトは、それぞれの [追加の栞](../../docs/SHIORI_ENGINE_PLUGINS_ja-jp.md#cpu-別の構成) から直接実行できます。3 種とも Mac 用の .NET を同梱しているため、Windows DLL の許可は不要です。作品に含まれるコードを実行するので、配布元を確認してください。

## 設定で許可する

1. ゴーストやプラグインを通常どおり導入します。NAR の導入だけで Windows DLL を実行することはありません。
2. Ourin の設定で「Windows DLL」を開き、用途を選んで「DLL を選択…」を押します。栞は通常 `ghost/作品/ghost/master/`、PLUGIN は `plugin/作品/` にある `descript.txt` の指定を確認します。SAORI は栞やゴーストが呼び出す補助モジュールです。
3. 必要な機能だけを許可します。既存の許可に新しい機能が自動で追加されることはありません。
   - x86・x64 では「依存 DLL」の「追加…」で補助 DLL を一つずつ選びます。確認画面が必要なら「ダイアログを許可」を選びます。
   - IL 専用と判定された .NET DLL では「.NET 限定インタープリターでの実行を許可する」を選びます。確認画面が必要なときだけ「.NET の確認ダイアログを許可」も選びます。補助 DLL は「依存 DLL」で個別に選びます。辞書と専用セーブは使えません。
   - 辞書が必要なら「辞書」の「追加…」で起動設定、辞書、必要な付属テキストを選びます。複数選択できます。例として YAYA では `yaya.txt` と、そこで指定される `.dic`・`.aym`・`.uka` や include 先が必要です。`dicdir,System_yaya` のようにディレクトリが指定されていれば、その中の各 `.dic` ファイルも選びます。親フォルダ全体を自動で渡す機能はありません。既存の変数ファイル、セーブ、個人情報を含むファイルは選択しないでください。
4. 栞では、必要に応じて「内蔵の栞よりこの DLL を優先する」を選びます。既定では内蔵エンジンが優先です。対応する栞で次回に状態を残したいときは「この栞のセーブをOurin専用領域に残す」を選びます。
5. ファイルの場所と SHA-256、対象の辞書・依存 DLL と各許可を確認し、「許可」を押して Ourin を終了・再起動します。ファイルの移動・更新後は「変更を確認」「再確認・変更…」から内容を見直して再許可します。「許可を解除」でも元ファイルは残ります。起動済みの DLL の切り替えには再起動が必要です。

**出所と内容を信頼できる配布物だけを許可してください。** ヘルパーは本体・依存 DLL と辞書を SHA-256 で再確認し、受け取ったバイト列を仮想メモリ上で扱います。ゲストのファイル名を macOS 上のファイル操作に流用しません。DLL の応答で Ourin が桜スクリプトやイベントを実行する場合があります。別プロセスでの実行だけで配布物の安全性は保証できません。

## 互換性と保存先

- `loadu` または `load`、`request`、`unload`、`request` 専用、`multi_load[u]`・`multi_request`・`multi_unload` の組を扱えます。`HGLOBAL` と一部の Win32 API をエミュレートします。ゲストの作業ディレクトリは `C:\Ourin\Module\` です。
- Ourin の内蔵 YAYA から Windows の SAORI を呼ぶ場合、`FUNCTIONEX` では `GET Version` で DLL が通知した文字コードを使います。`CHARSETLIB`・`CHARSETLIBEX` で明示した指定や `REQUESTLIB` の生の要求は維持します。
- [PE 形式](https://learn.microsoft.com/en-us/windows/win32/debug/pe-format)のネイティブ DLL では、仮想スレッド 1 本で本体と依存 DLL の静的 TLS を初期化します。初期値とゼロ領域の合計は DLL ごとに 1 MiB まで、初期化と終了のコールバックは 32 個までです。[遅延インポート](https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#the-delay-load-directory-table)のうち、未バインドの RVA 形式の遅延インポートは、許可した DLL と対応する API に限り、起動前に解決します。実行中に遅延ヘルパーを呼び出す方式、バインド済みアドレスやアンロード表を使う形式、別スレッドの起動、書き込みと実行の両方を必要とするセクションは未対応です。Windows の独自ウィンドウや描画、外部プロセス、ネットワーク、未実装 API を必要とする処理は動かせません。失敗時に Wine を自動起動することはありません。
- 辞書は DLL のフォルダ配下にある `txt`・`dic`・`aym`・`uka`・`kis`・`cfg`・`ini` のテキストを読み取り専用で渡します。辞書内のバイト値 1・2・5 の区切り文字は保持します。1 件 8 MiB 以下、合計 32 MiB 以下、128 件までです。シンボリックリンクや隠しファイルは対象外です。ネイティブ DLL 本体のファイルサイズは 256 MiB、展開後のイメージは 128 MiB、要求・応答は各 16 MiB までです。
- 栞の専用保存は既定でオフです。辞書を指定した `yaya.dll`・`aya.dll`・`aya5.dll` の標準変数ファイルと、`satori.dll`・`satoriya.dll` の保存・バックアップに対応します。対応する `load` または `loadu` と `unload`（multi 形式ならその組）を持ち、正常終了したときだけ保存します。書き込みが不完全な場合は前回のデータを残します。独自のファイル名への書き込みや既存セーブの取り込みには対応していません。Shared Value は ID と DLL 名が一致する場合に限り専用の `values.dat` を使います。
- 里々の `CopyFileA/W` は仮想領域の `satori_savedata.txt` または `.sat` から同じ拡張子の `satori_savebackup` へのコピーに限ります。`MoveFileExA/W` も同じ保存領域内のバックアップと一時ファイルからの置き換えだけを扱います。ホスト側のファイルを直接操作する権限は与えません。
- エミュレーターの保存先はユーザーの Application Support 内の `Ourin-WindowsDLL-Data` です。モジュールの実パス・SHA-256 と用途で分け、1 件 4 MiB までです。更新前のデータは残ります。元のゴーストやプラグインの保存領域、および通常の内蔵エンジンのセーブとは共有しません。
- 初期化の上限は通常 15 秒、辞書付き栞は 30 秒、辞書と依存 DLL の両方を指定した栞は 60 秒です。要求ごとに Ourin 側とヘルパー側の両方で期限を設けます。通常のヘルパーの上限は 10 秒、通常の翻訳の待ち時間は 2 秒です。`unload` は 2 秒までです。応答が壊れた場合や期限を超えた場合、接続を破棄します。ログで `[WindowsDLL]` と `[Ourin DLL]` を確認できます。
- 辞書と依存 DLL がある栞は、会話の途中で別の辞書を初期化することがあります。再生中の `get,property`、`embed`、`embedrestart` と `OnTranslate` は最長 10 秒、`raise` の GET は最長 20 秒待ちます。この `raise` だけヘルパーにも延長を伝えます。別スレッドで待つ間、同じ会話の続きは保留し、再生を中止・差し替えた場合は古い応答を破棄します。
- 同じ構成では、ローカルの `OnNotifySelfInfo`、`OnNotifyShellInfo`、`OnNotifyBalloonInfo` の処理中、選択中のシェルの吹き出し位置をゲスト内の `OurinShell/descript.txt` に用意します。内容は既存の `sakura`・`kero`・`char2`〜`char15` の `balloon.offsetx`・`offsety` と左右別の数値だけです。最大 4 KiB で、同じ項目の符号付き 16 ビット整数だけを反映します。項目の増減・重複、未完了の書き込みや辞書との衝突時は変更を破棄します。元のシェルを DLL が読み書きすることはありません。

### 依存 DLL と確認ダイアログ

- 本体のフォルダかその下にある同じ CPU 向けのネイティブ DLL を、1 件 32 MiB、合計 64 MiB、8 件まで指定できます。設定には `saori/yaya.dll` のように `/` で区切った相対パスを使います。半角英数字・`_`・`-`・`.` を使い、区切りと拡張子 `.dll` を含めて 128 文字までです。隠しファイル、親への移動、システム DLL 名、同じファイル名の重複、リンク、循環する静的依存は拒否されます。
- 静的インポートと `GetProcAddress` は、許可した依存 DLL の関数を名前または序数で解決します。転送エクスポートやシステム DLL の序数指定には対応しません。栞など本体のエントリーポイントには関数名が必要です。
- `LoadLibraryA/W` と `LoadLibraryExA/W` は許可した仮想パスを使います。後者はファイルハンドルが `NULL` で、フラグが `0` または `LOAD_WITH_ALTERED_SEARCH_PATH` の場合に対応します。後者のフラグでは `C:\Ourin\Module\saori\yaya.dll` のような仮想の絶対パスが必要です。依存先から呼ぶ DLL も本体の許可に加えます。Mac 上のフォルダの自動検索や、別の用途で許可済みの DLL の流用はしません。**依存 DLL も本体と同じ仮想メモリで動き、渡した辞書・専用セーブや表示許可を共有します。**
- MSVCRT の一部の文字列・メモリ操作、初期化、日時処理に対応します。コンソールやコマンド実行環境はありません。DLL から Mac の環境変数や端末にはアクセスできません。
- ゲスト内の通知イベントとセマフォに `CreateEventA/W`・`SetEvent`・`ResetEvent`・`CreateSemaphoreA/W`・`ReleaseSemaphore`・`WaitForSingleObject` が使えます。上限は 64 ハンドルで、別の DLL プロセスや Mac とは共有しません。未通知の有限待ちは直ちにタイムアウトし、未通知の無限待ちは非対応です。
- `wsprintfA/W` の整数・文字・文字列などに対応します。出力は終端込みで 1,024 バイトまで、書式引数は 10 個までです。浮動小数点の書式や上限を超える要求では停止します。
- `EnumDisplayMonitors`（HDC なし）と `GetMonitorInfoA/W` は 1920×1080 の仮想プライマリ画面を 1 台返します。実際のモニター構成は公開しません。言語 ID と既定ロケールは日本語です。
- Windows DLL の SAORI で `GET Version` の応答が `Sender: AYASAORI` かつ `Charset:` が明示的に空のときは、以降の要求を Shift_JIS で送ります。
- `WideCharToMultiByte` の `WC_NO_BEST_FIT_CHARS` 指定時は、変換して元に戻すと別の文字になる場合に代替文字を使います。配布版の里々から YAYA へ日本語の SAORI 要求を渡す経路でも、この指定を扱います。
- `MultiByteToWideChar` と `WideCharToMultiByte` は、日本語環境の既定値 932、936、949、950、1252、20932、51932、50220～50222、65001 に対応します。JIS の半角カナは 50220 で全角に変換し、50221 でエスケープ列、50222 で SO/SI を使います。[Windows のコードページ一覧](https://learn.microsoft.com/ja-jp/windows/win32/intl/code-page-identifiers)も参照してください。各方式の外字、変換フラグ、代替文字の挙動すべてを再現するものではありません。
- `MessageBox`・`MessageBoxEx`・`MessageBoxIndirect` の A/W 版の一部を、別の macOS ヘルパー `ourin-dll-dialog` で表示します。表示元は本体 DLL 名です。見出しと本文は DLL が指定するテキストで、Ourin が用意したボタンの選択結果を返します。入力フォーム、独自ボタン、コールバックや画像リソースは使えません。1 回の初期化・要求につき 1 回までで、30 秒経過、表示失敗、終了処理中は `0` を返します。表示待ちの時間は通常の処理期限と別に扱います。
- [TaskDialog](https://learn.microsoft.com/en-us/windows/win32/api/commctrl/nf-commctrl-taskdialog) と [TaskDialogIndirect](https://learn.microsoft.com/en-us/windows/win32/api/commctrl/nf-commctrl-taskdialogindirect) は、タイトル、主文、説明と標準ボタン（OK、はい、いいえ、キャンセル、再試行、閉じる）に対応します。`TaskDialogIndirect` の補足文と脚注は本文に続けて表示します。展開ボタンなどの操作はありません。選択時に `S_OK` とボタン ID を返します。30 秒以内に選択がなければ `E_FAIL` を返し、出力先に選択結果を書きません。独自ボタン、ラジオボタン、コールバックは使えません。
- `MessageBoxIndirectA/W` と両方の TaskDialog では、文字列を直接渡す形式と、[文字列リソース](https://learn.microsoft.com/en-us/windows/win32/menurc/stringtable-resource)の ID を指定する形式を扱います。読み取り先は本体 DLL または許可済みで読み込み中の依存 DLL にある `RT_STRING` です。言語は中立、日本語（日本）、日本語、英語（米国）、その他の順に探します。画像や独自の画面は読み込みません。
- [LoadStringW](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-loadstringw) と `LoadStringA` はダイアログの許可がなくても使えます。W 版は UTF-16 で返し、容量が 0 なら仮想メモリ内の読み取り専用領域を指すポインターを返します。A 版は CP932 で返し、容量が足りないときに 2 バイト文字の途中で切らないようにします。

### Windows 版の MailBox で伝言を残す

「Windows DLL」で用途を PLUGIN にして、MailBox の `main.dll` を選びます。「このプラグインの専用データベースを保存する」をオンにして、仮想 DB 名に `mailBox.db` と入力します。許可して Ourin を再起動してください。既存の DB ファイルを選ぶ必要はありません。

Ourin は初回に空の保存先を用意します。通常どおり終了すると伝言と既読状態が残ります。DLL の場所や内容、DB 名を変えると別の保存先になります。SQLite 3 の `DELETE` 方式に対応し、DB と一時ジャーナルは合計 4 MiB までです。保存には `unload` または `multi_unload` が必要です。依存 DLL や .NET と併用できません。

専用 DB の指定は Windows 用のネイティブ PLUGIN だけで使えます。Shared Value は対象外です。半角英数字で始まる 1〜64 文字の半角英数字・`_`・`-` と拡張子 `.db` を入力します。大文字と小文字の違いは無視します。DLL 側で同じ仮想フォルダにこの名前で作成します。Mac のファイルは開きません。

保存データは DLL の場所、ハッシュ、仮想 DB 名で分かれます。終了時に SQLite のヘッダーとページ数を確認し、チェックサムを含む 4 MiB 以下の `ODB1` 形式で保存します。WAL 方式、未完了のジャーナル、確定時にファイルが開いている状態、容量超過や異常終了では前回の保存を残します。データベースの中身は暗号化しません。

### .NET 限定インタープリター

32 MiB 以下の IL 専用 DLL を対象に、CIL の一部を解釈します。ホストの CLR、Mono、JIT は起動しません。`public static` の `Request`（大文字小文字を区別しない）が一つだけ必要です。次のいずれかを使えます。

| 入口 | データ |
|---|---|
| `string Request(string)` | UTF-8 の要求・応答 |
| `byte[] Request(byte[])` | バイト列をそのまま渡す |
| `IntPtr Request(IntPtr, ref int)` | 呼び出し中だけ有効な仮想バッファとバイト数 |
| `IntPtr Request(IntPtr, IntPtr)` | 第 2 引数はバイト数を保持する 32 ビット整数への仮想ポインター。`Marshal.ReadInt32` と `Marshal.WriteInt32` でこの値だけを読み書きできる |

`managed-length.cs` は後者の形式で長さを読み書きする試験用 SAORI です。`WindowsDLLBridgeTests` で、Shift_JIS で返る「表ソ」のバイト数、400 応答の扱い、再読み込みを確認できます。任意のホストメモリは参照できません。

要求と応答は各 1 MiB までです。同じ型の `loadu` / `load` と `unload` は任意です。静的メソッドの呼び出し、分岐、文字列処理、文字コード変換などの一部に対応します。混合モード、P/Invoke、リフレクション、未許可のアセンブリや多段の参照、ファイル・通信、例外処理は未対応です。未対応の命令やデータ量・命令数・再帰の上限に達した場合は処理を中止します。

補助の .NET DLL が必要な場合は、本体の「依存 DLL」で「追加…」を押し、同じフォルダかその下から選びます。選び直したら、実行を許可するチェックをもう一度入れてください。本体と同じ CPU 向けで、参照先と名前・バージョンが一致する署名なしの IL 専用 DLL が対象です。1 件 32 MiB、合計 64 MiB、8 件まで追加できます。

本体から直接呼び出す公開型の公開静的メソッドの一部に対応します。補助 DLL にフィールドや静的初期化処理がある場合、ほかの補助 DLL をさらに呼ぶ場合、ネイティブ DLL を呼ぶ場合は動作しません。辞書や専用保存も使えません。

`AssemblyRef` とファイル名・アセンブリ名・版、`TypeRef` の名前空間と型、`MemberRef` のメソッド名・引数・戻り値を検査します。カルチャは中立のみです。境界を渡せる値は `bool`、`int`、`char`、`string`、`byte[]` で、戻り値には `void` も使えます。親子で実行予算を共有し、実行前に両方の SHA-256 を再照合します。システムのアセンブリや GAC を検索しません。

`StringBuilder` での応答組み立てと、`Encoding.GetEncoding` による文字列変換に一部対応します。指定できる数値は上記のコードページ番号です。名前指定は `UTF-8`、`Shift_JIS`、`EUC-JP`、`ISO-2022-JP` などに対応します。`AppendLine` の改行は Windows と同じ CRLF です。

表示を個別に許可すると、`Request` 内から [MessageBox.Show](https://learn.microsoft.com/ja-jp/dotnet/api/system.windows.forms.messagebox.show) を 1 回呼べます。本文から順にタイトル、ボタン、アイコン、既定ボタンを取る 1〜5 引数の形式が対象です。Mac の確認画面で選んだボタンに応じて `DialogResult` の値が返ります。たとえば「はい」は 6、「いいえ」は 7、30 秒で時間切れになると 0 です。表示許可がない場合や未対応の呼び出しでは実行を中止します。初期化や終了時の表示、独自のフォームや XAML 画面は対象外です。

[WPF の MessageBox.Show](https://learn.microsoft.com/en-us/dotnet/api/system.windows.messagebox.show) は親ウィンドウを取らない 1〜5 引数の一部、[Visual Basic の Interaction.MsgBox](https://learn.microsoft.com/en-us/dotnet/api/microsoft.visualbasic.interaction.msgbox) は本文とタイトルを文字列で渡す標準的な呼び出しに対応します。どちらも同じ表示許可が必要です。WPF は試験用の呼び出し定義、Visual Basic は参照アセンブリを使って検証しました。

### 確認画面を再試験する

リポジトリのルートから実行します。`helper` にはビルド済みのエミュレーターを指定します。文字列リソースの作成に LLVM の `llvm-rc` が必要です。最後の試験では実際に macOS の画面を開き、試験用プロセスが自分のウィンドウの既定ボタンを押します。Windows DLL の設定や実際のゴーストは使いません。

```sh
helper="$PWD/build/wine-free-compat/Ourin.app/Contents/Helpers/ourin-dll-emulator"
tests=engines/windows-dll/tests
python3 -B "$tests/taskdialog_test.py" "$helper"
work="$(mktemp -d)"
xcrun --sdk macosx swiftc -swift-version 5 -O -parse-as-library -DOURIN_DIALOG_HELPER \
  Ourin/Compat/WindowsDLLDialog.swift engines/windows-dll/dialog/Presenter.swift \
  "$tests/DialogPanelTests.swift" -o "$work/OurinPanelTest"
"$work/OurinPanelTest"
python3 -B "$tests/dialog_flow.py" "$helper" "$work/OurinPanelTest"
```

### グラフ SAORI の Hanayu

`hanayu.dll` を SAORI として許可し、「ダイアログを許可」を選び、依存 DLL はすべて外します。エミュレーター設定では本体のパスとハッシュを照合し、Windows コードを実行せずに Ourin が `show` / `hide` を処理します。外部からの `EXECUTE` は拒否します。

棒・折れ線・レーダーには同じフォルダ直下の `hanayu.txt`（UTF-8 または Shift_JIS、256 KiB 以下）を辞書に追加します。設定の `graph`（`bar` / `line` / `radar`）、`title`、`max` を読みます。`show,usetime` は記録があれば、このゴーストの累計使用時間を分で表示します。日別履歴、`hanayud.txt`、背景画像は読みません。

## 起動設定ファイルを使う場合

通常の利用では不要です。`OURIN_WINDOWS_DLL_CONFIG` を指定すると設定画面の許可リストより優先されます。読み取れない場合も設定画面のリストには戻りません。例は展開済みのファイルを指定します。必要な辞書ごとに `--resource DLL FILE` を繰り返します。`FILE` の相対パスは DLL があるディレクトリを基準にします。

```sh
umask 077
dll="/absolute/path/to/ghost/example/ghost/master/yaya.dll"
settings="$(mktemp -d)/ourin-dll.json"
python3 engines/windows-dll/manifest.py --emulator --prefer-shiori "$dll" \
  --resource "$dll" yaya.txt --resource "$dll" probe.dic \
  --private-saves "$dll" > "$settings" &&
OURIN_WINDOWS_DLL_CONFIG="$settings" "/absolute/path/to/Ourin.app/Contents/MacOS/Ourin"
```

`--shiori` は通常の栞を優先し、`--prefer-shiori` は指定 DLL を内蔵より優先します。明示した macOS 版、SHIOLINK 設定、追加の栞の選択は維持します。`--plugin`、`--saori` も使えます。`--private-saves` は省略できます。許可する DLL や辞書が異なると、設定ファイルを再生成して再起動する必要があります。

### ルストリカの配布版 DLL を組み合わせて試す

通常の起動には内蔵の里々と YAYA を使えます。配布版同士の動作を比較する場合に限り、`ghost/master/satori.dll` を親にして `--dependency "$dll" saori/yaya.dll` を加えます。`--resource "$dll"` で `dic*.txt` に該当する 66 件、`satori_conf.txt`、`satori_bootconf.txt`、`saori/yaya.txt` と `saori/` の `.aym` 19 件を 1 件ずつ指定します。`.dll` 本体を辞書として指定する必要はありません。

次の試験は[対象の単体 NAR](../../docs/COMPATIBILITY_CURRENT_ja-jp.md) の SHA-256 を照合し、一時コピーの 2 本の DLL と 88 件のファイルをメモリ上の設定で許可します。ライツアウトの 6 操作、専用保存と再起動を確認します。手元の許可リストは変更しません。

```sh
nar="/absolute/path/to/Lost_You_Somewhere.nar"
work="$(mktemp -d)" &&
TEST_RUNNER_OURIN_TEST_BASE_DIR="$work" TEST_RUNNER_OURIN_DUAL_BALLOON_NAR="$nar" \
TEST_RUNNER_OURIN_LYS_PE_TEST=1 xcodebuild -project Ourin.xcodeproj -scheme Ourin \
  -destination 'platform=macOS' OURIN_BUILD_DLL_EMULATOR=YES \
  -only-testing:OurinTests/LostYouSomewherePETests test
```

同じ単体 NAR を AppKit で操作するには、プロジェクトのルートで次を実行します。試験用設定にはハッシュと相対パスなどの情報を記録し、Ourin の NAR インストーラーが一時フォルダに展開します。配布版の DLL が使われなかった場合は試験が失敗します。設定は毎回作成してください。

2 つの導入先を別々に使います。一方では `OnLightsoutStart` から開いた盤面で選択、やり直し、メニューへの復帰を確認します。もう一方では初回会話から終了・再起動まで進め、中クリック、ホイール、長押し、なで、頻度の設定、バルーンの切り替え、着せ替えを試します。追加シェルも試す場合は `TEST_RUNNER_OURIN_LYS_WHITE_NAR` と `TEST_RUNNER_OURIN_LYS_UNLAX_NAR` に両方の NAR の絶対パスを指定します。

```sh
nar="/absolute/path/to/Lost_You_Somewhere.nar"
work="$(mktemp -d)" &&
config="$(python3 -B engines/windows-dll/tests/lys-fixture.py "$nar")" &&
TEST_RUNNER_OURIN_TEST_BASE_DIR="$work" TEST_RUNNER_OURIN_DUAL_BALLOON_NAR="$nar" \
TEST_RUNNER_OURIN_LYS_WINDOW_TEST=1 TEST_RUNNER_OURIN_WINDOWS_DLL_CONFIG="$config" \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO OURIN_BUILD_DLL_EMULATOR=YES \
  -only-testing:OurinTests/LostYouSomewhereWindowsPlaybackTests test
```

### PLUGIN、確認画面、.NET の設定例

Windows 版 MailBox のような PLUGIN には、次のように仮想 DB 名を指定します。これで生成する設定には指定した PLUGIN だけが含まれます。

```sh
dll="/absolute/path/to/plugin/MailBox/main.dll"
python3 engines/windows-dll/manifest.py --emulator --plugin "$dll" \
  --plugin-database "$dll" mailBox.db
```

次は、補助 DLL と確認画面を使う栞、IL 専用の PLUGIN、Hanayu を一つの設定に登録する例です。必要な行だけを使ってください。各オプションの対象は用途を一つだけ指定した本体 DLL です。実パスを使い、`--dependency` は補助 DLL ごとに繰り返します。これらの追加許可は `--emulator` 専用です。

```sh
umask 077
native="/absolute/path/to/ghost/example/ghost/master/custom.dll"
plugin="/absolute/path/to/plugin/example/managed.dll"
graph="/absolute/path/to/ghost/example/ghost/master/saori/hanayu.dll"
settings="$(mktemp -d)/ourin-dll.json"
python3 engines/windows-dll/manifest.py --emulator \
  --shiori "$native" --dependency "$native" peer.dll --allow-dialog "$native" \
  --plugin "$plugin" --managed "$plugin" \
  --saori "$graph" --allow-dialog "$graph" --resource "$graph" hanayu.txt \
  > "$settings"
```

補助の .NET DLL を許可する場合は `--managed "$plugin"` に `--managed-dependency "$plugin" OurinLibrary.dll` を追加します。`allowManagedDependencies` が有効になります。ネイティブ用の `--dependency` と混在できません。

設定の `dependencies` には依存 DLL の相対パスと SHA-256、`allowGUI` にはネイティブ DLL の表示許可、`managed` には .NET の実行許可が入ります。上の例では .NET の画面表示は無効です。許可する場合に限り `--managed "$plugin"` の後に `--allow-managed-dialog "$plugin"` を追加し、`allowManagedDialog` が有効になったことを確認します。出力内容を確認してから、上の例と同様に `OURIN_WINDOWS_DLL_CONFIG` で指定して起動します。

## 開発者向けのビルドと検証

Xcode、Python 3、CMake、libclang と Rust/Cargo が必要です。`cargo fetch` でロック済み依存を用意すると、エミュレーターのビルドはオフラインで行えます。`portable/prepare.py` は固定した [Unicorn Engine](https://github.com/unicorn-engine/unicorn) のクレートのハッシュを照合し、ビルド用コピーだけに macOS のキャッシュ検出と Cargo の依存追跡の調整を加えます。Universal 2 ビルドでは、CPU ごとに CMake と QEMU の設定を分け、内部の命令生成先が出力先の CPU と一致することを検査します。

```sh
cargo fetch --locked --manifest-path engines/windows-dll/portable/Cargo.toml
OURIN_BUILD_DLL_EMULATOR=YES xcodebuild -project Ourin.xcodeproj -scheme Ourin \
  -configuration Debug -destination 'platform=macOS' build
```

`OURIN_BUILD_DLL_EMULATOR` の既定値 `AUTO` は、オフライン依存と CMake が揃った Debug ビルドでエミュレーターとダイアログの両ヘルパーを同梱します。`YES` はビルド必須、`NO` は同梱しません。複数アーキテクチャのビルドでは対象の Rust ターゲットも用意します。Release への同梱は明示指定が必要です。ローカル検証用の実装で、配布時のライセンス・対応ソースの提供方法・署名・Hardened Runtime は別途確認が必要です。[依存と変更点](portable/NOTICE.txt)を参照してください。

この検証では Xcode 27.2 を使いました。Xcode が既定の最低 OS を受け付けない場合、アプリのビルドには `MACOSX_DEPLOYMENT_TARGET=12.0`、テストには `MACOSX_DEPLOYMENT_TARGET=15.5` を付けて実行できます。Universal 2 版はビルド先を `-destination 'generic/platform=macOS'` にし、`ONLY_ACTIVE_ARCH=NO 'ARCHS=arm64 x86_64'` を追加します。

自作 DLL の検証には LLVM の `lld-link`、`llvm-dlltool`、`llvm-readobj`、`llvm-rc` も使用します。

```sh
bash engines/windows-dll/portable/build.sh "$(uname -m)"
root="$(bash engines/windows-dll/fixtures.sh --emulator)"
python3 engines/windows-dll/tests/test-portable.py
python3 engines/windows-dll/tests/test-emulator.py \
  build/engines/portable-dll/ourin-dll-emulator "$root/helpers"
TEST_RUNNER_OURIN_TEST_BASE_DIR="$root/test-data" \
TEST_RUNNER_OURIN_WINDOWS_DLL_CONFIG="$root.json" \
TEST_RUNNER_OURIN_DLL_TEST_ROOT="$root" \
OURIN_BUILD_DLL_EMULATOR=YES \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/WindowsDLLPolicyTests \
  -only-testing:OurinTests/WindowsDLLSettingsTests -only-testing:OurinTests/PortableDLLTests \
  -only-testing:OurinTests/WindowsDLLIntegrationTests test
```

依存 DLL と .NET の追加試験には `clang`、`lld-link`、`llvm-dlltool`、Mono の C# コンパイラ `mcs` を使います。`managed-test.py` に `--dotnet` を付けると、ローカルの .NET SDK の Roslyn でも自作の試験用 DLL を生成します。コンパイラはテストデータの作成にだけ使います。

```sh
helper="$PWD/build/engines/portable-dll/ourin-dll-emulator"
python3 engines/windows-dll/tests/dependency_test.py "$helper"
python3 engines/windows-dll/tests/delay_import_test.py "$helper"
python3 engines/windows-dll/tests/taskdialog_test.py "$helper"
python3 engines/windows-dll/tests/monitor_test.py "$helper"
python3 engines/windows-dll/tests/event_test.py "$helper"
python3 engines/windows-dll/tests/tls-test.py "$helper"
python3 engines/windows-dll/tests/crt-test.py "$helper"
python3 engines/windows-dll/tests/database_test.py "$helper"
python3 engines/windows-dll/tests/format_test.py "$helper"
python3 engines/windows-dll/tests/managed-test.py "$helper"
bridge="$(python3 -B engines/windows-dll/tests/bridge-fixtures.py)" &&
TEST_RUNNER_OURIN_TEST_BASE_DIR="$bridge/test-data" \
TEST_RUNNER_OURIN_WINDOWS_DLL_CONFIG="$bridge/manifest.json" \
TEST_RUNNER_OURIN_DLL_EXTENSIONS_DIR="$bridge" \
OURIN_BUILD_DLL_EMULATOR=YES \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/WindowsDLLBridgePolicyTests \
  -only-testing:OurinTests/WindowsDLLBridgeTests -only-testing:OurinTests/HanayuSaoriTests test
```

遅延インポートと .NET の補助 DLL を Ourin から試すには、次の手順を使います。`dotnet` には .NET SDK 10.0.401 の実行ファイルを指定します。テストは自作の PE32・PE32+ と C# の DLL のハッシュを固定しています。LLVM などのバージョンによって出力が異なる場合、アプリからの実行前に検査で止まります。`test_link.py` は参照するアセンブリの版、型の公開範囲、メソッドの引数や戻り値の違いも検査します。

```sh
linked="$(python3 -B engines/windows-dll/tests/link-fixtures.py "$(command -v dotnet)")" &&
python3 -B engines/windows-dll/tests/managed-dependency/test_link.py \
  "$helper" "$linked/linked-managed" &&
TEST_RUNNER_OURIN_TEST_BASE_DIR="$linked/test-data" \
TEST_RUNNER_OURIN_DELAY_IMPORT_DIR="$linked/delay" \
TEST_RUNNER_OURIN_LINKED_MANAGED_DIR="$linked/linked-managed" \
TEST_RUNNER_OURIN_WINDOWS_DLL_CONFIG="$linked/linked-managed/config.json" \
OURIN_BUILD_DLL_EMULATOR=YES \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/WindowsDLLDelayImportTests \
  -only-testing:OurinTests/WindowsDLLManagedDependencyTests test
```

`test-emulator.py` はダイアログの通信を検証します。実際の macOS の確認画面でボタンと時間切れを検証するには、画面を使えるセッションで次を実行します。上の `HanayuSaoriTests` のグラフ描画にも画面が必要です。

```sh
panel="$(mktemp -d)/panel-tests"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -DOURIN_DIALOG_HELPER \
  Ourin/Compat/WindowsDLLDialog.swift engines/windows-dll/dialog/Presenter.swift \
  engines/windows-dll/tests/DialogPanelTests.swift -o "$panel" && "$panel"
```

次の統合試験は自作の .NET DLL だけを使います。`mcs` 6.12.0.0 で作ったファイルの SHA-256 と照合し、表示の拒否、個別許可、選択または時間切れを確認します。表示された「Ourin CIL Test」で「はい」「いいえ」を選択するか、約 30 秒待ちます。

```sh
root="$(mktemp -d /private/tmp/ourin-compat.XXXXXXXX)"
mkdir -p "$root/cil-dialog" "$root/test-data"
mcs -nologo -optimize+ -platform:x86 -r:System.Windows.Forms -target:library \
  -define:DIALOG -out:"$root/cil-dialog/dialog.dll" engines/windows-dll/tests/managed-fixture.cs
TEST_RUNNER_OURIN_TEST_BASE_DIR="$root/test-data" \
TEST_RUNNER_OURIN_MANAGED_DIALOG_DIR="$root/cil-dialog" \
OURIN_BUILD_DLL_EMULATOR=YES \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/WindowsDLLManagedDialogIntegrationTests test
```

同梱する両 CPU 向けの実行部を作る場合は、`bash engines/windows-dll/portable/build.sh arm64 x86_64` を使います。両方の Rust ターゲットが必要です。実行部の CPU と、読み込む Windows DLL の CPU は別々に検証します。たとえば Intel Mac または Rosetta 2 が導入済みの Apple Silicon Mac では、ビルド済みの Universal 2 アプリから Intel 版を取り出して次のように動作確認できます。

```sh
app="/absolute/path/to/Ourin.app"
intel="$(mktemp -d)/ourin-dll-emulator"
lipo -thin x86_64 "$app/Contents/Helpers/ourin-dll-emulator" -output "$intel" &&
codesign --verify --strict "$intel" &&
python3 engines/windows-dll/tests/test-emulator.py "$intel" "$root/helpers"
```

実物の SSU を使う試験では、[Aosora の固定リビジョン](../aosora/UPSTREAM.json)の `ssp/data/compatmodules/ssu.dll` だけを `/private/tmp/ourin-XXXXXXXX/real-saori/` にコピーします。事前にそのコピーを `manifest.py --emulator --saori "$dir/ssu.dll"` で許可した設定を用意します。試験用の基準ディレクトリと設定ファイルに加え、`TEST_RUNNER_OURIN_PE_SSU_DIR="$dir"` を設定して `-only-testing:OurinTests/PortableRealSaoriTests` を実行します。この SSU の DLL はリポジトリにもアプリにも同梱していません。

[ロスト・ユー・サムウェアの再試験手順](../../docs/COMPATIBILITY_CURRENT_ja-jp.md#ロストユーサムウェアルストリカ)では、配布版の里々の終了・再読み込み・バックアップと、YAYA の `.aym` 読み込み・日本語の SAORI 応答を個別に確認できます。

通常の内蔵栞での画面試験には `TEST_RUNNER_OURIN_DUAL_BALLOON_NAR` に単体 NAR のパスを指定します。追加シェルも試すときは `TEST_RUNNER_OURIN_LYS_WHITE_NAR` と `TEST_RUNNER_OURIN_LYS_UNLAX_NAR` の両方に作者配布の NAR を指定します。`OurinTests/LostYouSomewhereTests` が各ファイルの SHA-256 を確認し、一時フォルダに導入します。この画面試験は配布 DLL の実行許可を使いません。

### 手元の Windows 版 PLUGIN で再試験する

`tests/plugin-fixtures.py` は検証した版の入力ファイルを SHA-256 で照合し、専用の一時フォルダとテスト用の許可設定を作ります。作品をダウンロードする機能はありません。`descript.txt`、`install.txt`、DLL と指定した辞書だけを複製します。既存の変数・DB・変換済みバンドルは使いません。作った許可設定はこの試験専用です。

| 元のパッケージを置くフォルダ | 試験 |
|---|---|
| `ukagakaPlugin_console`、`ukagakaPlugin_mailBox` | `PortableNativePluginTests` で 2 本の `main.dll` を同時に登録します。ゴースト別に受け取った伝言の選択、開封、既読状態の保存を調べます。 |
| `ukagakaPlugin_Inventory`、`UkagakaPlugin_DBdiary`、`stampcollection` | `PortableYayaPluginTests` で内蔵 YAYA と配布 DLL を比較します。`PortableYayaSaveTests` では 2 種類の配布 DLL と試験辞書を組み合わせ、日本語の変数を再起動後に照合します。 |

5 フォルダを `../OurinPlugins` の直下に置いた場合、Ourin のリポジトリ直下で次を実行します。

```sh
root="$(python3 -B engines/windows-dll/tests/plugin-fixtures.py ../OurinPlugins)" &&
TEST_RUNNER_OURIN_TEST_BASE_DIR="$root/test-data" \
TEST_RUNNER_OURIN_WINDOWS_DLL_CONFIG="$root/manifest.json" \
TEST_RUNNER_OURIN_PE_NATIVE_PLUGIN_DIR="$root/native-plugins" \
TEST_RUNNER_OURIN_PE_YAYA_PLUGIN_DIR="$root/yaya-plugins" \
TEST_RUNNER_OURIN_PE_SAVE_FIXTURES="$root/pe-saves" \
OURIN_BUILD_DLL_EMULATOR=YES \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/PortableNativePluginTests \
  -only-testing:OurinTests/PortableYayaPluginTests -only-testing:OurinTests/PortableYayaSaveTests test
```

どちらかの組だけを使うときは、作成コマンドに `--group native` または `--group yaya` を加え、対象外の環境変数と試験名を省きます。試験終了後も `$root` 内に一時コピーが残ります。作品やテスト用の設定を再配布しないでください。

### macOS 移植版の導入と再読み込みを確認する

手元に GoogleCalendar と simpleChatGPT の macOS 移植版がある場合、リポジトリのルートから次を実行します。試験は所定のハッシュと一致する `install.txt`、`descript.txt`、`main.dylib` を使い、一時 NAR に `{"StartMin":0}` の設定を作成します。利用中の設定ファイルや認証情報はコピーしません。

```sh
root="$(python3 -B engines/windows-dll/tests/plugin-fixtures.py ../OurinPlugins --group mac-ports)" &&
TEST_RUNNER_OURIN_TEST_BASE_DIR="$root/profile" \
TEST_RUNNER_OURIN_MAC_PLUGIN_FIXTURES="$root" \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/MacPluginPortTests test
```

`main.dll` の記載があっても `main.dylib` が選ばれること、`OnTalk` の発話通知と `OnSecondChange` が再読み込み後も届くことを確認します。外部サービスに接続する `OnCommunicate` や予定取得は実行しません。元の Windows 版で必要な `_beginthread` は未対応です。

### GhostSpeaker の発話通知を音声出力なしで確認する

次の試験は macOS 移植版 `ghost_speaker.dylib` とテスト用の Python ワーカーだけを組み合わせます。実際の音声サービスや設定ファイルは使いません。`--group speaker` で作った NAR は検証専用です。

```sh
root="$(python3 -B engines/windows-dll/tests/plugin-fixtures.py ../OurinPlugins --group speaker)" &&
TEST_RUNNER_OURIN_TEST_BASE_DIR="$root/profile" \
TEST_RUNNER_OURIN_SPEAKER_FIXTURE="$root" \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/SpeakerPluginPortTests test
```

`OnOtherGhostTalk` の再生前通知だけが `SpeakAsync` に届くことと、再読み込みを挟んだ 2 回の正常終了を確認します。再読み込み時に移植版のログ初期化警告が出ることがあります。

## 任意の別構成で Wine を使う場合

以前の Wine 用の起動設定ファイルも使えます。この節の準備はエミュレーターには不要です。

### 使用前の確認

- Wine はセキュリティサンドボックスではありません。実行した DLL は Wine から見えるファイルやネットワークにアクセスし、辞書やセーブを更新できます。専用の Wine prefix だけではこれを防げません。出所を確認できる配布物を、セーブを含めてバックアップした上で使ってください。
- 許可するのは Ourin が直接開く DLL の種類・実パス・SHA-256 の組です。**依存 DLL や辞書、栞が内部で呼び出す SAORI、子プロセスにはこの照合は及びません。** 配布物全体を信頼できることが前提です。未確認の配布物を調べる場合は、共有フォルダも通信もない使い捨ての仮想環境を使います。
- 設定ファイル・ヘルパー・Wine 本体は、ゴースト、更新先、ダウンロード先、Wine prefix から分けて管理します。配布物に同梱された設定ファイルは使わないでください。通常の macOS の実行制限はそのまま適用されます。

### Wine の手順

1. x86 と x64 を実行できる Wine、Python 3、Zig または両アーキテクチャの MinGW-w64 を用意します。試験環境は Apple Silicon、Rosetta 2、Wine 11.0 の WoW64 対応ビルド、Zig 0.15.2 です。以下はリポジトリ直下で実行します。パスは自分の環境に合わせてください。

   ```sh
   umask 077
   base="$HOME/Library/Application Support/Ourin-Windows"
   wine="/absolute/path/to/wine"
   prefix="$base/prefix"
   mkdir -p "$base"
   bash engines/windows-dll/build.sh "$base/helpers"
   HOME="$base" WINEPREFIX="$prefix" LANG=ja_JP.UTF-8 WINEDLLOVERRIDES='mscoree,mshtml=' "$wine" wineboot -i
   ```

   手元でビルド済みの `build/engines/windows-dll/ourin-dll32.exe` と `ourin-dll64.exe` を使う場合は、コンパイラの準備と `build.sh` を省略し、次の手順で `--helpers "$PWD/build/engines/windows-dll"` を指定できます。Wine と専用 prefix は別途必要です。

2. 展開後に実際に使う DLL だけを指定します。各オプションを繰り返せます。不要な種類は行ごと省略できます。出力を確認し、内容が正しい場合だけ使用します。

   ```sh
   python3 engines/windows-dll/manifest.py \
     --wine "$wine" --prefix "$prefix" --helpers "$base/helpers" \
     --shiori "/absolute/path/to/ghost/example/ghost/master/custom.dll" \
     --plugin "/absolute/path/to/plugin/example/bin/example.dll" \
     --saori "/absolute/path/to/ghost/example/ghost/master/saori/addon.dll" \
     > "$base/trusted.json"
   ```

   | 指定 | Ourin の選択規則 |
   |---|---|
   | `--shiori` | macOS 実装、追加エンジン、内蔵エンジンで解決できない栞を対象にします。 |
   | `--prefer-shiori` | この DLL については YAYA・里々など内蔵の判定より Windows 版を優先します。同じファイルに `--shiori` とは併記しません。`shiori.macos`、明示した SHIOLINK、ゴーストのネイティブモジュール、追加エンジンの選択は維持します。 |
   | `--plugin` | `descript.txt` の `filename` に対応する DLL を許可します。同じ ID の macOS 実装を優先します。実行ファイルのない旧移行記録だけが残っている場合も、許可した元 DLL を選べます。実行中の状態は `Windows DLL (Wine)` です。 |
   | `--saori` | SAORI 検索パスにあり、ネイティブ版や内蔵実装がない DLL を許可します。YAYA の `FUNCTIONEX` からは拡張子なしの名前でも呼べます。 |

3. Ourin を一度終了し、設定を渡して起動します。

   ```sh
   OURIN_WINDOWS_DLL_CONFIG="$base/trusted.json" "/absolute/path/to/Ourin.app/Contents/MacOS/Ourin"
   ```

   設定は起動時のプロセス環境から読みます。通常の起動に戻すと設定画面の許可リストが適用されます。配置変更や DLL の更新後は照合が失敗します。配布元と変更内容を再確認して設定を生成し直し、アプリを再起動してください。起動済みのモジュールはファイルの変更時に自動で切り替わりません。

### Wine での実行と制限

Ourin は PE の DLL 属性、CPU、エクスポートとハッシュを確認します。ヘルパーも Wine 側のファイルを開いて SHA-256 を再照合し、ハンドルを保持したままロードします。Windows のメインスレッドでメッセージを処理しながら、`__cdecl` と `HGLOBAL` を用いて要求を直列に渡します。`loadu` は UTF-8、`load` は Windows の OEM コードページを使います。従来の `request`、初期化のない `request` 専用 DLL、`multi_load[u]`・`multi_request`・`multi_unload` の組に対応します。

設定は 1 MiB、DLL は 256 MiB、要求・応答は各 16 MiB までです。初期化は 15 秒、個々の要求は呼び出し側の期限（最大 60 秒）、終了応答は 2 秒で打ち切ります。タイムアウト・異常な長さ・切断時はその接続を破棄し、同じ要求を自動再送しません。PLUGIN は実行中と情報のみを区別し、SAORI は次回のロード時にバージョンを再確認します。

ログの `[WindowsDLL] Host returned` に続く番号は、1〜2 がパス変換・ファイルオープン、3 がハッシュ照合、4 がロード（依存 DLL を含む）、5 がエクスポート、6〜7 が作業ディレクトリ・パスの文字コード、8 が DLL 自身による初期化失敗です。Shared Value だけは、既知の ID とファイル名が一致し、初回の失敗で空でない通常ファイル `values.dat` を新規作成した場合に限り、一度だけ新しいプロセスで再初期化します。

Win32 のウィンドウハンドル、Windows 版 SSP 固有の FMO・プロセス探索、.NET や追加ランタイム、ドライバー、独自の外部連携の完全な再現は保証できません。Ourin 側の窓やパスの表現には macOS の制約があります。特に `load` しかない古い DLL では、ディレクトリ名を OEM コードページで表現できる必要があります。

### Wine と自作 DLL での検証

上の手順で用意したテスト用の Wine と専用 prefix を使います。`fixtures.sh` が一時ディレクトリ内に試験用の DLL・ヘルパー・設定を新規作成します。実際のゴーストは不要です。

```sh
root="$(bash engines/windows-dll/fixtures.sh "$wine" "$prefix")"
TEST_RUNNER_OURIN_TEST_BASE_DIR="$root/test-data" \
TEST_RUNNER_OURIN_WINDOWS_DLL_CONFIG="$root.json" \
TEST_RUNNER_OURIN_DLL_TEST_ROOT="$root" \
xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  -parallel-testing-enabled NO -only-testing:OurinTests/WindowsDLLPolicyTests \
  -only-testing:OurinTests/WindowsDLLIntegrationTests test
```

Xcode がプロジェクト既定の macOS 11.0 をテスト対象として受け付けない場合、上記コマンドに検証用の `MACOSX_DEPLOYMENT_TARGET=15.5` を追加します。環境変数を渡さない通常のテストでは Wine を使う統合試験がスキップされます。[確認済みの範囲](../../docs/COMPATIBILITY_CURRENT_ja-jp.md)も参照してください。
