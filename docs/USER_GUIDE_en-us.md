# Using Ourin on a Mac

Ourin brings characters called ghosts to your desktop. Start your ghost once with the default settings. If it starts talking, you can leave Windows DLL support turned off.

> **Which build does this cover?** This guide describes the December 13, 2026 development build. The Windows DLL features require a build with the bundled helpers. The [0.2.0 Public Beta 1 release](https://github.com/eightman999/Ourin/releases/tag/v0.2.0-beta.1) has a different feature set.

## 1. Welcome a ghost

1. Open Ourin. If another copy is running, quit it first. Builds with the same application ID share settings and data.
2. Obtain a ghost from a source you trust. In Finder, use Open With and choose Ourin for the `.nar` file. Leave the archive intact.
3. Check the item and its destination before proceeding. Depending on the ghost, double-clicking a character starts a conversation or opens its menu.
4. Open Settings from the Ourin menu or press Command and comma. Use Command-Q when you finish so the app can save your progress.

**SHIORI** is the engine that writes the dialogue. **SAORI** supplies functions the engine can call. A **PLUGIN** handles events such as a ghost starting up or a menu selection.

### Choose a ghost each time you start Ourin

Open General in Settings, select ゴーストを起動時に選択する and click 設定を保存. Open ゴースト一覧… to mark favorites with a heart. With the heart filter active at startup, recent ghosts outside your favorites appear under 前回起動. If no favorites match, other results appear under ハート以外. In the search field, press Escape to clear the query or Return to move to the list.

Open 詳細設定 to change how close characters must be to snap to a screen edge or to one another, whether Ourin remembers window positions, and how early to announce calendar events. A distance of zero disables snapping. A reminder of zero minutes triggers at the start of the event. Click 設定を保存 to save.

### Adjust speech speed and destination

In Settings, open General and find 音声合成. You can set speech speed from 0.5× to 2×. Recorded audio keeps its original speed. Ourin uses macOS speech synthesis by default.

If you run an OpenAI-compatible speech server on this Mac, enter its port, model and voice. For Style-BERT-VITS2, enter the port, model ID and style. Click 読み上げ先を適用 to apply. Ourin only connects to `127.0.0.1` and expects WAV audio. The server receives the text to speak, including any alternate text. Style-BERT-VITS2 includes the text in the URL, which may appear in access logs. Use a trusted server that keeps the text on this Mac. To switch back, select macOS 標準 and apply.

### Starting ロスト・ユー・サムウェア (Lost You Somewhere)

Follow the link for ロスト・ユー・サムウェア from [the author's blog](https://earlduant.blog.fc2.com/). Get the standalone `Lost_You_Somewhere.nar` package. The ghost is distributed separately from Ourin.

1. Open the standalone NAR in Ourin to install ルストリカ and both the standard and Large balloons. The built-in SATORI engine calls the YAYA dictionaries directly. You can leave Windows DLL permissions off and run without Wine.
2. Choose the start option and confirm the initial settings. Click the balloon when the dialogue pauses. You can continue without giving a name. Move the pointer over the character when prompted.
3. After the introduction, press **M** with the character window focused, or double-click the character's hand to open the menu. Between conversations, hold the left button over the hand for at least half a second and release it, or move the pointer back and forth over the hand. You can also try a middle click. Scrolling down two notches there triggers a different response.
4. For larger text, choose 動作設定 → バルーン(吹き出し)の設定 → 大型バルーン使用. Select it again to switch back to the standard balloon.
5. To put on the cat ears and tail, choose 動作設定 → シェル(見た目)の設定 → 着せ替え → 猫耳セット. You can also right-click the character and choose 着せ替え(D) → 猫 / 猫耳セット. Choose it again to remove them. Quit with ⌘Q after the conversation.

After the introduction, open the author’s `white` or `unlax` shell NAR in Ourin. Right-click the character, open シェル(S) and choose the shell you installed. Select `master` to restore the original appearance.

In Lights Out, select a puzzle and click a cell. Choose 「最初からやり直す」 to restart or 「初期メニュー表示」 to return to the menu. We tested these controls in the development build by triggering the start event directly. We haven’t tested unlocking the game through the story.

To distinguish ghosts with the same name, quit Ourin and open Terminal in the folder containing the app. This example starts the version of Lost You Somewhere we tested. Its UUID may change with an update.

```sh
open ./Ourin.app --args --ghost m4n64KPs99B4GodmLythlw==
```

You can skip the executable that includes SSP for Windows.

### Crave The Grave (Haine)

Use [the author’s Haine.nar v1.5.3](https://github.com/apxxxxxxe/Haine/releases/tag/v1.5.3) with the matching `haine.plugin` engine. This combination was tested on Apple Silicon. You can leave Windows DLL support off.

1. If you already have `haine.plugin`, skip to step 2. The standard engine package omits this plugin. To build it, install Xcode, Python 3, Rust and Cargo, then run `python3 engines/haine/build.py --check` from the root of the Ourin source tree. The first build needs an internet connection.
2. In Ourin, open プラグインを探す・管理… → SHIORIエンジン → プラグインを導入… and select `haine.plugin`. Step 1 creates it at `build/haine/packages/haine.plugin`.
3. Open `Haine.nar` in Ourin. If the ghost is already installed, restart it. Click the balloon whenever the introduction pauses.
4. After the introduction, **double-click Haine’s head** and choose 話の続き (Continue) in the balloon. Once you finish all three parts of 邂逅, the menu includes トーク統計 (Talk statistics) and 回想 (Story history).

On a clean shutdown, the plugin saves your progress to `ghost/master/vars.json` inside the installed ghost. If Haine fails to start after an update, check the ghost and plugin versions first. A changed `haine.dll` requires a matching plugin.

## 2. If the ghost does not speak

| What the ghost uses | What to try first |
| --- | --- |
| YAYA, Satori or KAWARI | Try the built-in engine. Built-in KAWARI requires macOS 13 or later. |
| An additional macOS engine | Open プラグインを探す・管理… → SHIORIエンジン → プラグインを導入… and choose the `.plugin` package. |
| A Windows-only SHIORI, PLUGIN or SAORI | Approve only the required DLLs as described below. On Apple Silicon, this works without Wine or Rosetta 2. |

To assign an engine to one ghost, choose ゴーストに使用… and restart the ghost. Choose 自動選択に戻す… to restore automatic selection. The 21 optional engine packages built for this development version support both Apple Silicon and Intel. Older packages may support only one CPU. Check the macOS version required by each engine.

## 3. Approve a Windows DLL

1. In Settings → Windows DLL, select the role, then choose DLL を選択…. A SHIORI usually lives in the installed ghost’s `ghost/master/` directory. In `descript.txt`, look for the ghost’s `shiori` or the plugin’s `filename` entry.
2. If the module needs dictionaries, use 追加… under 辞書. For YAYA, select `yaya.txt` and the dictionaries and configuration files it references. If a plugin lists `dic,main.uka` and `dicdir,System_yaya`, include `main.uka`, then open `System_yaya` and select each `.dic` file. You can select several at once. Leave out private information and previous saves.
3. To try the original DLL for an engine Ourin already supports, select 内蔵の栞よりこの DLL を優先する. An explicit macOS module or an engine assigned to this ghost still takes priority.
4. Choose only the options you need from the next section. Check the paths, SHA-256 hashes and file list, then choose 許可.
5. Quit and reopen Ourin. Try the ghost or menu that needs the module. Installing a NAR alone never activates a Windows DLL.

> **Before you approve**　Ourin may act on Sakura Script commands and events returned by a DLL. Only approve modules and dependencies whose source and contents you trust.

## 4. Dialogs, dependencies and .NET

### Show confirmation dialogs

Turn on ダイアログを許可 to show standard buttons for supported `MessageBox`, `TaskDialog` and `TaskDialogIndirect` calls. Dialogs can also display Japanese text from the DLL’s string table. Ourin displays extra text and footers from `TaskDialogIndirect` after the main message. Check the calling module at the top of the macOS dialog before choosing a button. Ourin sends your choice back to the DLL. The window closes without a selection after 30 seconds. A call can show one dialog.

For the graph module `hanayu.dll`, choose SAORI and enable dialogs. Add the adjacent `hanayu.txt` under 辞書 for bar, line and radar charts. Ourin draws these charts itself and leaves the original DLL unexecuted. The `usetime` chart shows the ghost’s cumulative minutes. Daily history and custom Win32 interfaces are unsupported.

### Add a dependency

Select the parent DLL, then choose 追加… under 依存 DLL. If `main.dll` calls `helper.dll`, open the approval for `main.dll` and add `helper.dll`. Add each further dependency explicitly.

Choose a DLL for the same CPU in the parent’s folder or one of its subfolders. The parent can read the selected DLL and call functions by name or ordinal. For unbound RVA delay imports, Ourin resolves approved DLLs and supported APIs before startup. Windows system DLLs cannot be added. Ourin does not search other directories or the internet for missing libraries.

### Use a .NET module

For a ghost with `dnproxy.ini` and C# or VB source, try the D.N.Proxy engine first. Use Rosalind for `Ghost.csx` or Kanahebi for Python scripts written for Kanahebi. Each optional package includes .NET for macOS and works without permission to run Windows DLLs. These engines run code from the ghost, so use them only with sources you trust.

Eligible files display .NET 限定インタープリター. Check the option to use the interpreter, review the selection, and approve the module. The interpreter reads a subset of Common Intermediate Language (CIL). You do not need to install .NET on your Mac.

The interpreter supports some static `Request` methods that use strings, byte arrays or virtual memory.

If the main assembly needs another .NET DLL, choose **追加…** under **依存 DLL** and select it from the same folder or a subfolder. Confirm execution again after changing the selection. The library must be unsigned, IL-only and built for the same CPU. Its assembly name and version must match the reference in the caller. You can select up to eight libraries, with a limit of 32 MiB per file and 64 MiB in total.

Ourin supports selected public static methods on public types called directly by the main assembly. Libraries with fields or static initializers, calls through another library and calls to native DLLs are unsupported. Managed modules cannot use dictionaries or private saves.

If the module needs a confirmation dialog, also select .NET の確認ダイアログを許可. Ourin handles selected Windows Forms and WPF `MessageBox.Show` calls and Visual Basic `Interaction.MsgBox` calls. It returns the selected button to the DLL. Each request can show one dialog. It closes automatically after 30 seconds. Custom forms, XAML views and P/Invoke are unsupported.

## 5. Saves, updates and revocation

Windows SHIORI saving starts off. With dictionaries selected for a supported YAYA, AYA or Satori DLL, turn on この栞のセーブをOurin専用領域に残す. On normal shutdown, Ourin writes to `Ourin-WindowsDLL-Data` in Application Support. The DLL needs both initialization and shutdown functions. An incomplete write leaves the previous data in place. Ourin leaves the original saves unread and unchanged.

- **After an update**　Choose 変更を確認, open 再確認・変更…, check the changed files and approve again. A new parent DLL path or hash uses a separate save location. Previous data stays available in its original location.
- **To stop using a module**　Select 許可を解除 and restart Ourin. The original DLL and dictionaries remain on disk.

### What plugins receive

In the development build, plugins that subscribe to speech events can receive the ghost’s script and the text you type in the communication box. Ourin excludes responses to password dialogs from these events. If a plugin connects to an external service, check where it sends data and whether charges apply.

A bundled macOS port named `main.dylib` takes precedence even if the descriptor names `main.dll`. Use plugins from sources you trust. Revoking Windows DLL approval leaves the macOS port enabled.

### Keep messages in the Windows version of MailBox

In Windows DLL settings, select PLUGIN and choose the MailBox `main.dll`. Turn on このプラグインの専用データベースを保存する and enter `mailBox.db` as the virtual database name. Approve the module and restart Ourin. You can leave any existing database in place.

Ourin starts with an empty private store. Quit normally to keep messages and their read status. Changing the DLL path, its contents or the database name selects a separate store. The helper supports SQLite 3 in `DELETE` journal mode, with a combined limit of 4 MiB for the database and temporary journal. The plugin must provide `unload` or `multi_unload`. This option cannot be combined with dependency DLLs or .NET.

### Conversation history

Ourin keeps the last 200 messages per ghost. For a message longer than one million characters, it encrypts the part beyond that limit and moves it to a temporary file. If writing fails, the entire message stays in memory. Ourin removes the file when the ghost closes. A forced quit may leave an encrypted file behind. The decryption key is never saved.

### Downloaded files and transfer details

In the development build, Ourin normally places HTTP downloads in the ghost’s `ghost/master/var` directory. Authors can use `--file` to set a filename or `--nofile` to pass up to 128 KiB of text to the SHIORI without saving a file. Ourin discards error bodies by default. With `--keep-error-body` it can retain some of them. Responses such as HTTP 204 and authentication challenges leave the saved file intact.

For a transfer with `--info`, Ourin reports available details such as the protocol and elapsed time to the SHIORI before the success or failure event. When HTTPS with `--http3` cannot use HTTP/3, macOS chooses an available protocol.

## 6. Troubleshooting

| Problem | What to check |
| --- | --- |
| Approval is unavailable | Check for the bundled helper, the role, required checkboxes and any launch configuration override. |
| A dictionary is unavailable | Choose `txt`, `dic`, `aym`, `uka`, `kis`, `cfg` or `ini` text files in or below the module directory. Limits are 8 MiB per file, 32 MiB total and 128 files. |
| A dependency is unavailable | Check the directory and CPU. Keep the relative path within 128 characters. Use ASCII letters, digits, `_`, `-` and `.` in names. Limits are 32 MiB per file, 64 MiB total and eight files. Links and system DLLs are rejected. |
| An approved module will not start | Check the engine assignment and dictionaries. If a Windows API, packer or .NET instruction is unsupported, Ourin will not switch to Wine automatically. |
| Text looks wrong or a feature is missing | Note the ghost, Ourin and macOS versions, selected engine, steps and error message. Remove personal information and credentials from logs before sharing. |

[Website](https://furinlab.com/ourin/) · [Compatibility](https://furinlab.com/ourin/compatibility/) · [Report a problem](https://github.com/eightman999/Ourin/issues)
