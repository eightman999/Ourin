# SSP を正解にした互換テストのデータ作り（ssp-oracle）

CrossOver（Wine）の上で SSP 2.9.41 と公式の SHIORI DLL を動かし、その実測値を Ourin のテストの正解データにする道具一式です。
Ourin 本体は Wine を使いません。Wine を使うのは、正解データを作るこの手順だけです。

作ったデータは `OurinTests/Fixtures/ssp-oracle/` に置き、次のテストが読み込みます。CrossOver が無い環境でも、テストはそのまま実行できます。

| テスト | 正解データ | 比べるもの |
|---|---|---|
| `SSPOracleYayaTests` | `yaya_oracle.json` | 公式 YAYA（Tc608-6）と `yaya_core` の、組み込み関数・構文の評価結果 |
| `SSPOracleSSTPTests` | `sstp_oracle.json` | SSTP 応答（ステータス・Script・ヘッダ）と、SSP が栞へ渡した SHIORI 要求（イベント・Reference・ヘッダ） |
| `SSPOracleScriptTests` | `sstp_oracle.json`（category `script-to-shiori`） | 栞の応答スクリプトを実行したときの OnTranslate と、`\![raise]` 等で栞へ届く要求 |
| （記録のみ） | `boot_sequence.json` | SSP がゴースト起動時に送る SHIORI 要求の並び |

`*_known_diffs.json` には、実測と Ourin が食い違っていて未修正のものを並べています。テストはこれを `withKnownIssue` で包むため、Ourin を直すと「既知の差分が起きなかった」としてテストが失敗します。そのときは一覧から外してください。

## 中身

| ファイル | 役割 |
|---|---|
| `shiori_probe.c` | 公式の SHIORI DLL を読み込み、要求を順に送って応答をファイルに書く Windows 用プログラム |
| `oracle_shiori.c` | SSP が送る SHIORI 要求をすべて記録し、`C:\oracle\respond\<ID>.txt` の内容を応答として返す検証用の栞 |
| `yaya_cases.txt` / `yaya_oracle.py` | YAYA のケースと、記録・比較の手順 |
| `sstp_cases.py` / `sstp_oracle.py` | SSTP のケースと、記録の手順 |
| `known_diffs.py` | Ourin のテストが書き出した観測結果から、既知の差分一覧を作る |

## 環境を作る

1. CrossOver でボトルを作る。名前は `ourin-ssp-oracle`（環境変数 `OURIN_ORACLE_BOTTLE` で変えられる）。

   ```bash
   /Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/cxbottle --bottle ourin-ssp-oracle --create --template win10_64
   ```

2. SSP（`ssp_2_9_41f.zip`）をボトルの `C:\SSP` に展開する。
3. 公式 YAYA の `yaya.dll`（Tc608-6）を `C:\oracle-dl\yaya-Tc608-6\yaya.dll` に置き、SSP 同梱の Emily4 の `ghost/master/messagetxt` を `C:\oracle-dl\messagetxt` に写す。
4. Windows 用のプログラムをビルドする（`brew install mingw-w64` が必要）。

   ```bash
   cd tools/ssp-oracle
   i686-w64-mingw32-gcc -O2 -static -o shiori_probe.exe shiori_probe.c
   i686-w64-mingw32-gcc -O2 -shared -static -o oracle_shiori.dll oracle_shiori.c -Wl,--kill-at
   ```

5. 検証用ゴーストを `C:\SSP\ghost\oracle` に作る。シェルは Emily4 の `shell` を写し、`ghost/master` に `oracle_shiori.dll` と次の `descript.txt` を置く。ほかのゴーストは `ghost` フォルダから外し、SSP がこのゴーストで起動するようにする。

   ```text
   charset,UTF-8
   type,ghost
   name,OracleGhost
   sakura.name,Oracle
   kero.name,OracleKero
   shiori,oracle_shiori.dll
   ```

6. SSP を起動する。

   ```bash
   /Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine --bottle ourin-ssp-oracle --cx-app 'C:\SSP\ssp.exe'
   ```

## 正解データを作り直す

```bash
python3 tools/ssp-oracle/yaya_oracle.py record     # 公式 YAYA の値を記録（SSP は不要）
python3 tools/ssp-oracle/sstp_oracle.py boot       # SSP 起動直後に実行する
python3 tools/ssp-oracle/sstp_oracle.py record     # SSP に SSTP を送って記録（約 5 分）
```

記録中は SSP のゴーストに触らないでください。マウス操作のイベントは除いていますが、スクリプトの実行中にクリックすると結果が変わります。

## 既知の差分一覧を作り直す

```bash
python3 tools/ssp-oracle/yaya_oracle.py compare --write-known
```

SSTP とスクリプトの一覧は、Ourin のテストが書き出す観測結果から作ります。

```bash
TEST_RUNNER_OURIN_ORACLE_DUMP=/tmp/ourin-oracle-dump xcodebuild -project Ourin.xcodeproj -scheme Ourin \
  CODE_SIGNING_ALLOWED=NO -only-testing:OurinTests/SSPOracleSSTPTests -only-testing:OurinTests/SSPOracleScriptTests test
python3 tools/ssp-oracle/known_diffs.py /tmp/ourin-oracle-dump --write
```

## 注意

- SSP 側の値は、Wine（CrossOver 26.3）の上で動かしたものです。画面描画やウィンドウの前後関係は Windows と違うことがあるため、ここでは扱いません。
- SSP は、SSTP で直接送られたスクリプトの `\![raise]` などを実行しません。スクリプト経由のケースは、栞の応答（Value）にスクリプトを入れて実行させています。
- `%username` は、このボトルの SSP の初期設定（`crossover`）です。
