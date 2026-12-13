# Ourin の互換性照合

## 2026-12-13 の更新

### Crave The Grave（ハイネ / Haine）v1.5.3

[作者配布の Haine.nar](https://github.com/apxxxxxxe/Haine/releases/tag/v1.5.3) と [専用の SHIORI プラグイン](../engines/haine/README.md) を Apple Silicon の Mac の一時領域へ導入した。NAR の SHA-256 は `1d3dfc305411539b226196376466db1114db27609c0658d17d293bfab7e74b2f`。起動時に `haine.dll` の SHA-256 を照合し、同じ版の Rust ソースからビルドしたイベント処理を SHIOLINK 子プロセスで実行する。Windows DLL の実行許可は不要。[初回の操作](USER_GUIDE_ja-jp.md#crave-the-grave-haine)

- **Ourin の画面と入力**　`HaineTests.firstBootRestartAndDoubleClick` で初回の `OnBoot` を 23 回のページ送りで最後まで再生し、立ち絵を確認した。正常終了後に再起動し、髪・頭・目の重なりと頭の当たり判定を照合した。AppKit の合成ダブルクリックで、専用バルーンに「話の続き」と同梱フォントの「×」が表示され、「話の続き」の選択で `OnAiTalk` の会話が始まった。テスト中のみ一部の待ち時間を短縮した。
- **栞の応答と保存**　`engines/haine/test_shiolink.py` で「邂逅」の第 1〜3 話の応答、通常メニューへの切り替え、再起動後の解放状態を確認した。正常終了時のセーブとバックアップ、途中切断時の保存抑止、破損したセーブの保全、別版の DLL の拒否も確認した。
- **動作環境**　Apple Silicon の Mac で arm64 と Rosetta 2 経由の x86_64 の両方を試した。どちらも専用の栞のテストと、Ourin の画面での初回会話から再起動後の会話再開まで通過した。Intel 実機は未確認。
- **描画**　540 × 900 ピクセルの 9 層のうち最前面だけを替える試験で、合成前の処理を再利用するようにした。6 フレームの出力は変更前とバイト単位で一致し、合成時間の中央値は手元の測定で約 1,178 ms から約 12 ms になった。作品全体のフレームレートは測定していない。
- **範囲**　第 2・3 話の全ページ、全衣装、全イベントの画面操作は未確認。別の `haine.dll` を使う版は再検証と対応プラグインのビルドが必要。

### ロスト・ユー・サムウェア（ルストリカ）

[作者ブログ](https://earlduant.blog.fc2.com/)から案内されている単体版 `Lost_You_Somewhere.nar` を、一時領域に新規インストールした。使用した NAR の SHA-256 は `9aaca3c6fa56a1939882bf91339791caa376bb0155fedee6daab24493c0bc28e`。作品・辞書・保存データはこのリポジトリに同梱しない。[初回の操作](USER_GUIDE_ja-jp.md)。

- **読み込み**　内蔵の里々が `saori/yaya.dll` を指定した場合に、Ourin が同じフォルダの設定と辞書を内蔵 YAYA へ渡した。辞書 19 件を読み込み、Windows DLL を実行せずに SAORI 応答を返した。専用バルーンの通常版と Large 版を読み込み、シェルの吹き出し位置はセッション用のコピーで切り替えた。
- **動作**　`LostYouSomewhereTests` が AppKit のウィンドウを開き、初回設定、名前を伝えない場合の会話、ポインター移動、M キー、手のダブルクリックを再現した。両方の操作で 6 項目のメニューが現れた。終了処理後にセーブを確認し、同じ導入先で `OnBoot` から再開して M キーでメニューを開いた。元のシェル設定の内容は変わっていない。
- **終了時の辞書処理**　YAYA の `SPLIT(REQ.ARGS)` が配列で渡された文字列と区切りを受け取り、タグ内のカンマを保持する。`STRFORM(REQ.ARGS)` も配列から書式と値を順に取り出す。里々は閉じ括弧のないタグを行末までの文字列として扱う。
- **メニューと表示**　「動作設定」からバルーン設定に進み、文字だけの選択肢と画像付きの選択肢を同じ吹き出し内で扱えることを確認した。「大型バルーン使用」を切り替えると、吹き出しの画像は 328×179 → 379×202 → 328×179、文字サイズは 12 → 14 → 12、相方の吹き出しの縦位置は 249 → 272 → 249 と変化し、元のシェル設定は変わらなかった。
- **再起動後のメニュー**　「話をする頻度」で吹き出し内の選択肢 47 件と既定値の 180 秒を確認した。選択肢の表示中に `OnSecondChange` と `OnMinuteChange` の両方を発生させ、元の 47 件と選択期限を保ったまま 180 秒を選べた。メインメニューに戻り、大型バルーンに切り替えてから通常版に戻した。
- **長押しとなで**　再起動後、手の上で主ボタンを押して 0.76 秒後に離した。配布辞書の `timerraise` が 0.5 秒後に発火し、`OnMouseUp` に応答があった。同じ操作で `OnMouseClick` は発生しなかった。手の上でボタンを押さずに動かし続けると `OnMouseMove` にも反応した。
- **ホイール操作**　手の上で中ボタンを押すと [OnMouseClickEx](https://ssp.shillest.net/ukadoc/manual/list_shiori_event.html#OnMouseClickEx) の `Reference4=hand`、`Reference5=middle` に応答があり、同じクリックを通常形式では再送しなかった。下に 1 目盛りずつ 2 回回すと、2 回目の `OnMouseWheel` で会話が変わった。別の試験用栞で中ボタンの旧形式（`Reference5=2`）、サイドボタン、ボタンを離した時点で応答があった場合のクリック抑止も確認した。
- **着せ替え**　同じシェルを読み直す場合も、`OnNotifyShellInfo` の直後、`OnShellChanged` の前に新しい着せ替え一覧を [OnNotifyDressupInfo](https://ssp.shillest.net/ukadoc/manual/list_shiori_event.html#OnNotifyDressupInfo) で栞に伝える。バルーンの往復後に作品の「シェル(見た目)の設定」→「着せ替え」から「猫耳セット」を選べた。Ourin の着せ替えメニューでも表示を切り替え、当たり判定が 6 か所増えることを確認した。耳と尻尾を通ったマウス移動の `Reference4` は順に `catear`、`tail` となった。解除後は画像と当たり判定が元に戻った。
- **実物の Windows DLL の個別試験**　配布版の `satori.dll` に設定と辞書 68 件を読み取り専用で渡し、`version`、`OnFirstBoot`、`OnBoot`、`OnClose` で本文付きの 200 応答を得た。専用保存から再起動して終了し、前回の保存内容とバックアップの一致を確認した。`saori/yaya.dll` には `yaya.txt` と `.aym` 19 件を渡した。AYASAORI が文字コードを空欄で返す場合に Shift_JIS で日本語を送受信し、タグの除去、分割、書式変換を確認した。この試験は DLL ごとの通信と保存を対象とし、応答スクリプトは再生しない。
- **配布版の里々から配布版の YAYA を呼ぶ試験**　`LostYouSomewherePETests` では `satori.dll` が `LoadLibraryExW` で個別許可した `saori/yaya.dll` を読み込み、両方の設定と辞書 88 件を参照した。`WideCharToMultiByte` の `WC_NO_BEST_FIT_CHARS` に対応し、日本語の SAORI 要求を処理した。ライツアウトの 6 操作は `OnLightsoutCall` が返す `embed` の引数を検査して `OnLightsoutEmbedCall` に渡した。200 応答に加え、`ErrorDescription` と未展開の式がなく、マス選択、やり直し、メニュー復帰で選択肢が正しく変わることを確認した。専用保存から再起動し、元の辞書・DLL と保存先を分離した。[再試験手順](../engines/windows-dll/README.md#ルストリカの配布版-dll-を組み合わせて試す)を参照。
- **配布版 DLL と画面操作**　`LostYouSomewhereWindowsPlaybackTests` で配布版の里々と YAYA を同時に使い、初回の会話から M キー・手のダブルクリック、終了、専用保存からの再開まで通した。再開後に中クリック、ホイール、長押し、なで、47 項目からの選択、バルーンの大小切り替え、猫耳の着せ替え、追加シェル 2 種と元のシェルへの復帰を確認。ライツアウトは開始イベントから吹き出し内で 6 回クリックし、盤面の画像変化と復元を確認した。アイテムの説明表示と選択も別に試験した。
- **タイマーと操作の継続**　[SHIORI の Status](https://ukatech.shillest.net/ukadoc-spec/spec_shiori3.html) を、予約イベントの発火時と `raise`、`embed`、プロパティの応答時にも付ける。作品が `\C\1\c` で相方の説明だけを消したときに、もう一方の選択肢と期限を保つ。配布辞書の `\f[cursorstyle,nop]` と `\f[anchormethod,0]` は指定形式に合わないため無視する。選択肢の見た目が SSP と異なる可能性がある。
- **保存と元データ**　Apple Silicon と Rosetta での単体起動試験では、初回の `OnGetBalloonExist` と終了時の `OnTranslate` を処理し、2 回目の終了で前回の保存とバックアップが一致した。2 本の DLL と設定・辞書 88 件はすべて元のハッシュと一致した。
- **アニメーション**　まばたき用の画像 6 枚と切り替え用の画像 5 枚を読み込んだ。[サーフィステスト用の一覧設定](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfacetable/)で除外した部品も、アニメーションのコマとして参照できる。`SurfaceOverlayOrderingTests` では [SERIKO の base](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/) の連続再生、コマごとの当たり判定、停止後の復元も確認した。
- **追加シェル**　初回設定後、`accept,ルストリカ` を持つ 2 つの NAR を一時領域に導入した。`master` → `white`（298 × 360）→ `unlax`（616 × 650）→ `master` と切り替え、ポーズ 0 で当たり判定、バルーンの位置、画像の復元を確認した。`unlax` は着せ替え 149 項目を読み込み、ほかの重ね着を保って背中のパーツを付け外しできた。

- **ライツアウト**　物語の進行フラグを変更せず、試験用の環境で `OnLightsoutStart` を直接発火した。表示された通常版バルーン上を座標指定で 6 回クリックし、問題選択、別の問題への切り替え、回答開始、マスの操作、やり直し、初期メニューへの復帰を確認した。やり直し後・復帰後の画像はそれぞれ操作前と一致した。配布版の `yaya.dll` と内蔵 YAYA を別々に呼び、画面遷移 10 件で SAORI の `Result` が全文一致することも確認した。
- **文字コードと配列検索**　配布版との比較 26 件で `CHARSETTEXTTOID` と `GETSTRBYTES` の結果が一致した。内蔵 YAYA は [YAYA の文字コード番号](https://github.com/YAYA-shiori/yaya-shiori/blob/985f90e8d014a55bb8c1a86ab085e4a25fd05ada/manifest.h)に合わせ、指定のないバイト数は Shift_JIS で計算する。`ASEARCH` と `ASEARCHEX` は検索値を先に置く形式に対応し、従来の配列を先に置く形式も受け付ける。
- **範囲**　キーボードとマウスは AppKit の合成イベントで試験した。物語を進めてのミニゲーム解禁、全問題のクリア、ほかの追加シェル、全選択肢、Windows 版のセーブ移行は未確認。別の配布版では動作が変わる場合がある。

再試験は `TEST_RUNNER_OURIN_DUAL_BALLOON_NAR` に上記単体 NAR の絶対パス、`TEST_RUNNER_OURIN_TEST_BASE_DIR` に空の一時フォルダを指定し、`OurinTests/LostYouSomewhereTests`、`OurinTests/BalloonSurfaceDescriptorTests`、`OurinTests/SatoriSaoriTests` を実行する。

追加シェルの切り替えも試す場合は `TEST_RUNNER_OURIN_LYS_WHITE_NAR` と `TEST_RUNNER_OURIN_LYS_UNLAX_NAR` の両方に、作者配布の各 NAR の絶対パスを渡す。照合する SHA-256 は `OurinTests/LostYouSomewhereTests.swift` にある。

配布 DLL も試す場合だけ、上記の環境変数に `TEST_RUNNER_OURIN_LYS_PE_TEST=1` を加え、`xcodebuild` で `OURIN_BUILD_DLL_EMULATOR=YES` と `-only-testing:OurinTests/LostYouSomewherePETests` を指定する。試験は NAR のハッシュを照合し、一時コピーの許可情報をメモリ上だけに保持する。通常の起動には DLL の許可は不要。

### 選択肢の説明表示

吹き出し内の `\q` と `\__q` では、ポインターが入ると [OnChoiceEnter](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceEnter)、静止すると `OnChoiceHover` が発生する。ラベル、ID、追加引数を順番に渡し、項目を離れたときは引数なしの `OnChoiceEnter` を送る。通常の `\_a` リンクは `OnAnchorEnter` と `OnAnchorHover` を使う。

ルストリカの配布辞書に試験用の `OnExtramodeSearchItem` 選択肢を渡した。`\C\1\c` で始まる応答で 2 つ目の吹き出しにアイテム説明が表示され、元の選択肢もクリックできた。この試験では散歩モードの解禁やアイテムの入手までは確認していない。別のテストで、説明を表示しても元の選択期限とタイムアウト通知用のスクリプトが変わらないことを確認した。

選択肢やクリック待ちが残る間は、台本が `\e` で終わっていても時刻通知に `Reference3=0` を付ける。先に受け取った時報の応答も、利用者の操作で別の台本が始まった後には再生しない。`GhostInteractionCompatibilityTests` で別のゴーストが同時に発話できることも確認した。

### UUID による指定（SSP 2.9.35 以降）

[UKADOC](https://ukatech.shillest.net/ukadoc-spec/list_propertysystem.html#uuid) に従い、`descript.txt` の `metainfo`、`githubrepo` から組み立てた URL、`homeurl`、`name` の順で最初に使える値に `uuid_base` を連結し、UTF-8 の MD5 を Base64 で表す。ネットワークアクセスや栞への問い合わせは行わない。UUID は DLL の SHA-256 許可とは独立している。

- 起動時の `--ghost`、ゴーストの呼び出しと切り替え、シェル・バルーンの変更、プラグインの宛先に利用できる。
- ゴースト、シェル、バルーン、プラグインの一覧から `uuid`、`uuid_base`、`metainfo`、`githubrepo` を取得できる。`history` の記録はこの起動中のもの。`lastinstalled` にはこの起動中に導入に成功した対象を使う。
- [SSTP の宛先と一覧取得](SSTP_DISPATCHER_GUIDE_ja-jp.md)は同名の 2 体と、宛先が見つからない場合も試験した。

### Wine を使わない栞・PLUGIN・SAORI

Apple Silicon の macOS で、Wine と Rosetta 2 を使わずに次の経路を確認した。実配布物は作業コピーを使った。通常は内蔵版や追加エンジンを優先する。Windows DLL の実行は明示的に許可した場合に限る。[設定手順と制限](../engines/windows-dll/README.md)

| 経路 | 実行した試験 |
|---|---|
| 内蔵の栞 | `PortableGhostTests` で bonsyou、cafe_adapt、emily4、HiroShinosawa、rin、sakura の辞書を読み、初回・通常起動を確認した。macOS 13 以降は華和梨も内蔵し、`KawariIsolatedGhostTests` で ikaga の日本語の応答を確認した。 |
| macOS の確認画面 | 自作 x86 / x64 DLL の `MessageBox`、`TaskDialog`、`TaskDialogIndirect` を AppKit で表示し、選択結果が同じ要求に戻ることを確認。標準ボタンの組み合わせ 63 通りを試験した。`MessageBoxIndirectW` と `TaskDialogIndirect` では DLL 内の `RT_STRING` から日本語を取得し、画面で選んだ値を返した。独自の画面、コールバック、入力欄には未対応。 |
| 依存 DLL | 親と同じフォルダか配下で、個別に許可した同じ CPU の DLL を使う。静的インポート、未バインドの RVA 形式の遅延インポートの起動時解決、`LoadLibrary`・`LoadLibraryEx` 経由の呼び出し、関数名と序数による解決を確認した。任意の検索パス、システム DLL の序数、転送エクスポートには非対応。 |
| .NET | 自作の IL 専用アセンブリで静的な文字列、バイト配列、ポインター形式の要求と応答を確認。バイト数を `ref int` または `IntPtr` で渡せる。後者は長さ専用の仮想ポインターで `Marshal.ReadInt32` と `Marshal.WriteInt32` に対応する。専用ヘルパーで CIL を解釈し、`StringBuilder` と日本語の文字コード変換を一部扱う。Windows Forms と WPF の `MessageBox.Show`、Visual Basic の `Interaction.MsgBox` は個別許可でボタンの選択を返す。WPF は互換性試験用の呼び出し定義を使用。独自のフォーム、XAML 画面、P/Invoke は対象外。 |
| .NET の補助 DLL | 個別に許可した同じ CPU 用の署名なしの IL 専用 DLL で、公開型の公開静的メソッドを直接呼ぶ場合に限る。自作栞から「表ソ😀」を含む応答と再読み込みを確認。バージョン・引数・戻り値の不一致、非公開の型やメソッド、フィールドや静的初期化処理を含む補助 DLL を拒否した。 |
| .NET の SAORI | `WindowsDLLBridgeTests` で `IntPtr Request(IntPtr, IntPtr)` 形式の試験用 DLL を読み込み、Shift_JIS の「表ソ」、不正な入力への 400 応答、再読み込みを確認した。 |
| Hanayu | 許可した `hanayu.dll` の `show` / `hide` を AppKit へ転送。棒・折れ線・レーダーの表示を確認。元の DLL の直接実行は `CreateThread` で停止する。 |
| 仮想画面とイベント | `EnumDisplayMonitors` は 1920×1080 のプライマリ画面 1 台を列挙する。ゲスト内の通知イベント、整数・文字列の `wsprintfA/W`、CP932 と UTF-16 の変換を自作の x86 / x64 DLL で確認した。 |
| Windows の栞 DLL | `PortableRealShioriTests` で bonsyou、cafe_adapt、emily4 の各 YAYA と HiroShinosawa の里々を元の DLL で実行した。辞書・設定は順に 19、45、50、24 件。各 DLL で version、OnFirstBoot、OnBoot、OnClose の本文、unload、専用セーブからの再起動を確認した。里々では保存前の内容とバックアップが一致した。さらに `PortableYayaSaveTests` では 3 件の YAYA に試験用辞書を渡し、別プロセスで日本語変数を読み戻した。 |
| 栞を指定しての再起動 | `PortableRealShioriTests` でルストリカの `satori.dll` と読み取り専用ファイル 68 件を指定した。Ourin の栞選択から配布版を呼び出し、初回起動、通常起動、終了と次回の起動を確認した。`PortableYayaSaveTests` では、ルストリカ・Inventory・stampcollection に含まれる 3 種の `yaya.dll` をそれぞれ試験辞書と組み合わせた。別プロセスで再読込した日本語の変数が元の値と一致し、元のフォルダには変数ファイルを作らなかった。 |
| YAYA 製 PLUGIN 3 本 | `PortableYayaPluginTests` で通常の登録から起動する内蔵 YAYA と、許可した配布版 `yaya.dll` を個別に呼ぶ経路を照合した。`dic,main.uka` と `dicdir,System_yaya` を含む構成を読み込み、両経路で 3 本の `version`、うち 2 本の起動イベントとメニュー台本、残る 1 本のメニューに対する 204 と日本語の入力欄を開く台本を確認した。入力欄の操作や個別のデータ保存はこの試験の対象外。 |
| macOS 移植版 PLUGIN 2 本 | `MacPluginPortTests` で GoogleCalendar と simpleChatGPT の移植版を一時 NAR から導入。`main.dll` の指定から `main.dylib` を選び、発話前の通知と `OnSecondChange` が 204 を返すことを再読み込み後も確認した。アカウントとの連携・外部送信は未検証。Windows 版は `_beginthread` が未対応。 |
| GhostSpeaker 移植版 | 実物の `ghost_speaker.dylib` を試験専用のワーカーに接続した。再生前だけ日本語の発話 1 件が渡り、再読み込みの前後で正常終了した。移植版から 2 回目のログ初期化に警告あり。実際の合成・再生やクラウドへの接続は行っていない。 |
| PLUGIN の発話通知と再読み込み | `PluginBridgeIntegrationTests` で、購読指定に従って発話前後の `OnOtherGhostTalk` に Reference0〜5 を渡し、パスワード欄への応答は除外することを確認した。初期化に失敗した PLUGIN は登録情報だけを保持する。再読み込みでは処理中の要求が完了してから旧 PLUGIN を解放し、新しいタイマーの動作を確認した。 |
| Emily4 の「話しかける」 | `YayaEmily4RegressionTests` と配布版 `yaya.dll` の照合で、未変更の辞書は通常の `user` と本文の 2 引数、`Guest` を使う `ECHO/1.0` の 4 引数の両方で 204（発話なし）を返した。一時的な試験用辞書で通常の `OnCommunicate_User` と ECHO の分岐も個別に検証した。 |
| 静的 TLS を使う Windows 版 PLUGIN | `PortableNativePluginTests` では別々のフォルダの `main.dll` 2 本を一緒に登録した。console は version 1.0.0、空のメニューは 204。MailBox は version 1.0.2、起動イベント、メニューの台本を確認した。専用 DB 名を `mailBox.db` としてテスト用の日本語の伝言を作成し、2 回目に未読一覧から開封、3 回目に既読一覧への移動と保存内容の一致を確認した。元の PLUGIN フォルダに DB は作られない。Windows のコンソール、外部コマンドや別スレッドの起動は行わない。 |
| MailBox の個別メール | テスト用のゴースト 2 組に同じ番号の伝言を用意した。`notifyplugin` で伝言を登録し、`raiseplugin` で開いた吹き出しに別の PLUGIN のリンクが加わった状態で「個別メール」をクリックした。メニューを開いたゴーストの件名と本文が表示され、もう一方の伝言は混ざらなかった。外部へのメール送信は行っていない。 |
| Windows の PLUGIN | `PortableRealPluginTests` で SAKNIFE の version、OnGhostBoot、メニューの Script と Event を確認した。Shared Value では日本語の書き込みと、再ロード後の読み出しを確認した。プラグイン固有の外部操作や Windows の画面は検証対象外。 |
| Windows の SAORI | `PortableRealSaoriTests` で [Aosora の固定リビジョン](../engines/aosora/UPSTREAM.json)にある `ssu.dll` を使用。GET Version の Shift_JIS に合わせて日本語の文字数・分割と、YAYA の `FUNCTIONEX` からの置換を確認した。明示的な文字コードは維持する。同じフォルダの `hanayu.dll` は初期化中に未対応の `CreateThread` を呼び、実行できなかった。 |
| x86・x64 の自作 DLL | `WindowsDLLIntegrationTests` とヘルパーの直接試験で、栞、PLUGIN、SAORI、multi 専用、初期化のない request、辞書と保存の分離、破損データや応答期限超過を確認した。 |
| macOS の追加エンジン | `ShioriEnginePluginTests` で 21 種の実行用パッケージを個別に一時導入し、通常の選択経路でロード、要求、終了、再ロードを確認した。 |
| アプリの単体起動 | 専用の識別子と一時データを使う作業コピーで、実物の YAYA DLL に試験辞書を渡し、SAKNIFE を同時起動した。日本語の起動応答、キャラクターと吹き出しの画面内表示、専用セーブ、正常終了を確認した。内蔵 YAYA の試験辞書から実物の SSU を呼ぶ構成でも、置換後の日本語を含む起動応答とウィンドウの表示を確認した。自作の栞と PLUGIN の組では、保存された許可設定から 2 つのプロセスを起動し、8 ポイントの移動と完了通知を確認した。 |
| AppKit での再生 | 上記 Windows 栞 4 件と内蔵の華和梨 1 件の応答を使い、初回 5 場面、通常起動 5 場面、終了 4 場面を再生した。各試験でキャラクター 24 点の不透明画素と吹き出し 22 点の空表示との差を確認した。表示に使わない命令など計 282 トークンを除き、終了命令だけの bonsyou の終了応答を外した。実配布物の全操作を実行する試験には含めていない。 |

設定で許可する DLL も辞書も内容とパスを照合する。専用保存を有効にした栞は Ourin 側の別領域を使う。確認画面、依存 DLL、.NET の利用には各機能の個別許可が必要。上記を超える Windows API、スレッド追加、バインド済みの遅延インポート、書き込み可能な実行セクションには未対応。未対応の場合に自動で Wine を起動することはない。

ローカル検証版は Universal 2。Apple Silicon 上の arm64 実行に加え、実行部の x86_64 版は Rosetta 2 上で同じ自作 DLL の試験に通った。Intel 実機と旧 macOS は未確認。追加の栞 21 種には両 CPU 用の実行ファイルを用意した。旧版のパッケージには arm64 専用のものがある。[CPU ごとの構成とバージョン](SHIORI_ENGINE_PLUGINS_ja-jp.md#cpu-別の構成)を参照。画面試験は WindowServer 上のウィンドウ番号とディスプレイ内の実座標を照合する。Spaces の切り替えを待つ場合は `TEST_RUNNER_OURIN_DISPLAY_TRANSITION_SECONDS` で全場面を通した追加の待機秒数を指定できる（既定 0、上限 120）。

## SSP 2.9.44〜2.9.47 との互換性（2026-12-13）

[SSP 公式配布](https://ssp.shillest.net/)の 2.9.47 までを照合した。対応範囲と実行試験は次のとおり。Windows 版 SSP との全件比較は行っていない。

| 基準 | Ourin の変更と検証 |
|---|---|
| [2.9.44](https://changelog.de10.moe/entry/2026/12/06/213158) | 同じ音声を連続再生しても `\_V` と `\![sound,wait]` がそれぞれの再生完了まで待ち、台本を再開する。`SoundPlayerTests` で実際に WAV を再生した。 |
| [2.9.45](https://changelog.de10.moe/entry/2026/12/08/154054) | 同期・非同期移動の置き換え、中断、緩急、[完了イベント](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMoveComplete)、移動中の見切れ・重なりと `--option=force-overlap-events`、[シェル側の判定率](https://ukatech.shillest.net/ukadoc-spec/descript_shell.html#seriko.overlap.ratio)に対応した。通知の途中にゴーストが終了した場合も残る宛先に届ける。`MoveCompletionTests`、`OverlapTransitionTests`、`EventSessionLifecycleTests` で確認した。 |
| [2.9.45 の入力](https://ukatech.shillest.net/ukadoc-spec/list_sakura_script.html#bang-gamepad-keyassign) | キー割り当て、仮想パッド 4、入力元の Reference、早送りとの競合をゴーストごとに扱う。`GamepadCompatibilityTests` で AppKit のキーイベントから配送までを確認した。実ゲームパッドの操作は未検証で、アナログ入力は macOS の GameController に依存する。 |
| [2.9.44〜46 の負荷対策](https://changelog.de10.moe/entry/2026/12/09/165115) | SERIKO の範囲定義を共有し、未使用アニメーションの走査と複製を削減した。`SerikoLargeSurfaceTests` で 58 面に各 1,025 件を定義し、実行状態と個別編集を確認した。Ourin の窓はサーフェス画像に合わせてリサイズする。|
| [オフライン出力](https://ukatech.shillest.net/ukadoc-ssp/option.html) | `--offline-dump` は栞やゴーストを起動せず、各サーフェスとコマの外接矩形で PNG を出力する。ルストリカの 16 枚で 298×360、65×50、60×50 の 3 種類の寸法を確認した。連番出力ではまばたき 4 コマと浮遊 12 コマを検証し、浮遊の範囲を含む共通サイズは 298×366 になった。`OfflineSurfaceDumpTests` で範囲指定、着せ替え、連番、当たり判定と顔領域、CSV、既存ファイルの保護を検証した。画像マスク式の当たり判定、全アニメーションの時間進行、詳細な構文診断には差がある。 |
| [発言履歴](https://changelog.de10.moe/entry/2026/12/09/165115) | 表示用の発言をゴーストごとに 200 件まで保持する。`BacklogStorageTests` で、1 件の 100 万文字を超える部分のみを暗号化して一時 SQLite に退避し、閲覧時に復元することを確認した。書き込みに失敗すると全文をメモリに残す。終了時に削除し、強制終了で暗号文が残っても鍵は永続化しない。SSP のスクリプトログと保存対象が異なり、制御タグだけのスクリプトは発言履歴に加えない。Ourin は本文の履歴と診断ログを分け、巨大な要求の診断だけを省略する。`ShioriRequestLogTests` では 120 万文字の Reference が欠けずに届く。 |
| [2.9.46 の一覧](https://changelog.de10.moe/entry/2026/12/09/165115) | `\![open,ghostexplorer]` はネイティブ一覧を開く。フォルダごとのお気に入り、絞り込み、押下中のハート、起動・Finder 操作を分けた。`GhostExplorerTests` で同名項目・再走査とウィンドウの再利用を確認した。ダークモードの配色はシステムに従う。 |

### [2.9.47 の変更](https://changelog.de10.moe/entry/2026/12/13/083606)

| 項目 | 開発版の動作と確認した範囲 |
|---|---|
| ゴースト一覧・詳細設定 | 起動時の選択は任意。ハートで絞り込んでも、前回起動した候補を別枠に表示し、ハートの該当者がいなければ他の候補も出す。作業領域の端とキャラクターへの吸着距離を個別に指定できる。位置の保存を止める設定と予定通知の既定時間を追加。`GhostExplorerFilterTests` では起動時のウィンドウで検索、選択の復元、候補を起動せずに閉じる操作を確認した。ほかに `AdvancedSettingsTests`、`InputMonitorRoutingTests` を実行した。 |
| [通信の詳細](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPInfo) | `--info` は通信を試みたときだけ、成否にかかわらず 1 回通知する。証明書の通知があればその後、完了・失敗の前。イベント名は HTTP が `OnExecuteHTTPInfo`、RSS・iCal・WebSocket は `OnExecuteRSS_Info`、`OnExecuteICal_Info`、`OnExecuteWebSocket_Info`。OS から得られない値は省略する。WebSocket は接続時の情報だけが対象。 |
| HTTPS と WebSocket | `--http3` は HTTPS の接続候補に HTTP/3 を加える。最終選択は macOS に従う。公式サイトへの GET で HTTP/3 と TLS 1.3 を確認した。ローカル HTTP・WebSocket で送受信、自己署名証明書の HTTPS・WSS で検証失敗と通知順を確認した。[WebSocket.org の公開試験用サーバー](https://websocket.org/tools/websocket-echo-server/)への WSS 接続では Upgrade 101、相手証明書、SSLInfo → Info → Open の通知順と正常切断を確認した。アプリのデータフレームの送信はローカルのみ。 |
| 本文と保存 | HTTP エラーの本文は既定で破棄し、`--keep-error-body` で明示した場合に残す。HEAD、204、304 などで保存済みファイルを空にしない。`--nofile` は 128 KiB、RSS・iCal は 16 MiB まで。`HTTPTransferTests`、`HTTPStreamingCancelTests` でループバック通信と中断を確認した。Shift_JIS と EUC-JP のパラメーター、変換済みの入力ファイル、`multipart/form-data` の区切りと本文を受信側で照合した。 |
| RSS・カレンダー | RSS の期間・件数、iCal の終日・複数日・繰り返し・除外日・通知時刻の一部に対応。`schedule-add` の `--notify` は予定ごとの指定を優先する。予定はゴースト単位でローカル保存。独自タイムゾーンの変換や日内の繰り返し、繰り返し予定の登録には未対応。 |
| [音声合成](https://ukatech.shillest.net/ukadoc-ssp/speech_synthesis.html)・入力 | 読み上げ速度は 0.5〜2 倍。既定は macOS。利用者が指定した場合だけ `127.0.0.1` の OpenAI 互換 `/v1/audio/speech`、または Style-BERT-VITS2 の `/voice` に POST し、WAV を受け取る。外部転送を行わないサーバーを選ぶ。`LocalSpeechLoopbackTests` では端末内の試験サーバーから無音 WAV を取得し、`AVAudioPlayer` による順次再生、再生中・応答待ちの停止を確認した。実際の合成エンジンやマイク入力は未確認。音声入力パレットは確定操作と終了時の停止を分けた。 |
| 吹き出し・PLUGIN | 行の計測結果を有限件数で再利用。PLUGIN の `204` 応答に含まれた台本を再生しない。終了時は受け付けた `OnGhostExit` とプラグインの終了処理が済むまで待つ。`BalloonTextMetricsTests`、`PluginResponseIsolationTests`、`CloseAllSequenceTests` が対象。 |

手元の環境で公開サイトへの接続も試す場合は、`TEST_RUNNER_OURIN_VERIFY_SITE_TLS=1` を設定して `HTTPSPublicEndpointTests` を実行する。接続先と回線によって HTTP/2 などになる場合がある。

### Windows の栞・PLUGIN・SAORI（任意の Wine 構成）

任意導入の [Wine 用 DLL ホスト](../engines/windows-dll/README.md) を追加した。既定は無効。許可した x86 / x64 の DLL を別プロセスで呼び出す。PLUGIN の応答では `Value` をデータとして保持し、`Script` と `Event` を再生・配送に使う。起動時の値だけの応答がゴーストの台本に割り込む問題を修正した。[DLL 仕様](https://ukatech.shillest.net/ukadoc-spec/spec_dll.html) · [PLUGIN 仕様](https://ukatech.shillest.net/ukadoc-spec/spec_plugin.html)

| 試験環境 | 確認内容 |
|---|---|
| macOS、Ourin、Wine 11.0、自作 DLL | `WindowsDLLPolicyTests` と `WindowsDLLIntegrationTests` でパス・種別・SHA-256、照合後の差し替え、x86 / x64、multi 専用、request 専用、SHIORI 2.2 変換、文字コード、PLUGIN メニュー、YAYA の `FUNCTIONEX`、異常終了と応答期限を確認した。実ウィンドウで起動・移動・キー入力後の応答を検査した。単体起動でも栞と PLUGIN を同時に設定し、キャラクターと吹き出しの両方が WindowServer の表示中一覧に載ること、8 ポイントの移動、完了 ID と状態、正常終了を確認した。 |
| 共有フォルダ・ネットワークなしの x86 仮想マシン、Linux 版 Wine 11.0、同じヘルパー | 作業コピーの原本文 5 と例題、ikaga の華和梨、emily4・bonsyou・cafe_adapt の YAYA、HiroShinosawa の里々の計 6 件で、version・初期化・起動・終了・unload を実行した。6 件とも起動と終了の応答に本文があった。SAKNIFE はメニューの Script と Event、Shared Value は初期化の再試行後にテスト値の書き込みと読み戻しを確認した。Shared Value の version とメニュー要求は 400。SAORI の fill_desktop はバージョン要求まで確認した。この Wine 構成での実配布 DLL の試験は仮想マシン内に限った。 |
| macOS の追加エンジン | `ShioriEnginePluginTests` で 21 種の実パッケージを個別に一時導入し、通常の選択経路でロード、要求、終了、再ロードを確認した。 |
| 配布 DLL の応答を macOS で再生 | 仮想マシンで得た 5 体の起動 5 場面・終了 4 場面で、キャラクター 14 点の不透明画素と吹き出し 13 点の空表示との差を確認した。元の SHIORI 応答を復号する AppKit 試験と、本文を渡して WindowServer の表示中一覧を確認する試験の結果が一致した。外部操作など計 62 トークンを再生から除き、終了命令だけの bonsyou の終了応答は表示検証から外した。 |

`RealGhostDisplayTests/testIsolatedWindowsDLLResponsesRenderInAppKit` の入力は `TEST_RUNNER_OURIN_WINDOWS_DLL_REPLAYS` に渡す JSON 配列ファイル。各要素に `ghostRoot`（ゴーストのコピー）、`scriptPath`（文字コード変換前の SHIORI 応答）、`eventID`、`outputDirectory` を指定する。マニフェストや `TEST_RUNNER_OURIN_TEST_BASE_DIR` を含め、パスは一時領域内の絶対パスに限る。画面上の確認には同じ構成で `scriptPath` に UTF-8 の本文を用意し、`TEST_RUNNER_OURIN_REAL_GHOST_DISPLAY_CASE` を渡して `testIsolatedBootResponseDisplaysRealGhost` を実行する。

## 2026-12-01〜02 の互換性照合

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
| Haine v1.5.3 | `python3 engines/haine/build.py --arch universal2 --check`、`HaineTests` | 作品専用の SHIOLINK プラグインを arm64 と x86_64（Rosetta 2）で確認。一括検証した 21 種とは別に[ローカルでビルド](../engines/haine/README.md)する。 |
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
