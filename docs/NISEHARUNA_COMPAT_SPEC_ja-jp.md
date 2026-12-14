# 偽春菜期の配布物の互換仕様メモ

作成日: 2026-12-13
位置付け: [後方互換 統合計画](LEGACY_COMPAT_INTEGRATION_PLAN_ja-jp.md) の WS-C（C-3、C-4）の成果物。Ourin で偽春菜期の配布物を読み、動かすための仕様。

## 0. 対象と方法

| 版 | 表記 | ビルド | 入手した形 |
|---|---|---|---|
| phase 35 | あれ以外の何か with "偽春菜" v3.7.35h.95-2000 phase 35 | 2001-01-05 | 本体一式 |
| phase 37.52 | 同 v3.7.37h.95-2000 phase 37.52 publictest 010117-A | 2001-01-17 | phase 35 への差分 |

- 展開したファイルを Ghidra で逆コンパイルし、読んだ内容を書き起こした。配布物を Windows 上で実行したことはない。2026-12-14 に利用者の了承を得て、`shiori.dll` と `mai.dll` の機械語だけを CPU エミュレーターで動かし、Swift 実装の出力と照合した（§3.3 の「元の DLL との照合」）。続けて phase 35 の `sakura.exe`・`piro.dll`・`makoto.dll`・`sakura.dll`・`tomoyo.dll` も同じ方法で動かし、本体の台本の組み立てを照合した（§9 の「元の本体との照合」）。
- 暗号化データは復号を独自に実装し、2 版の 73 ファイルすべてで結果を確かめた。
- 根拠となる関数のアドレス、逆コンパイルの出力、復号したデータは解析拠点（6fwindows の `C:\RE`）にあり、このリポジトリには置かない。
- この文書は当時の台本・辞書・画像の内容を載せない。載せるのは形式と手順だけ。

**確度の表記**　〔確定〕は呼ぶ側と呼ばれる側の両方、または実データとの照合で確かめたもの。〔コード〕は読み込み側の処理を読んだが、検体に実物がなく結果を確かめていないもの。〔推定〕は状況からの推測。

## 1. 構成

本体 `sakura.exe` と、役割ごとの DLL に分かれている。後の SHIORI が受け持つ仕事は、この時期は `shiori.dll` と `piro.dll` の 2 つに分かれていた。

| モジュール | 役割 | 版の識別 | 後の仕様との対応 |
|---|---|---|---|
| `sakura.exe` | 本体。表示、タイマー、SSTP、当たり判定の集計、メタ文字列の展開 | — | ベースウェア |
| `data/shiori.dll` | 偽 AI。辞書から文を生成する | phase 37.52 で `SHIORI/1.1` | SHIORI の `GET Sentence`、`GET Word`、`GET Status` |
| `data/piro.dll` | 台本の供給。`#キー` で台本を引く | `PIRO/1.0` | SHIORI のイベント応答 |
| `data/makoto.dll` | 表示直前の言い換え | — | MAKOTO |
| `plugin/*/*.dll` | ヘッドラインセンサー | `HEADLINE/1.0` | HEADLINE |
| `mai.dll` | 乱数（Mersenne Twister）。37.52 で MD5 を追加 | — | — |
| `ayu.dll` | SNTP による時計合わせ | — | — |
| `sakura.dll`、`tomoyo.dll` | 画像の読み込み。37.52 で `sakura.dll` が `kano.dll` に替わる | — | — |

人格（後のゴースト）ごとのフォルダは `persona\<名前>\` で、無ければ `data\` を使う〔確定〕。

## 2. 呼び出しの共通規約〔確定〕

| 項目 | 内容 |
|---|---|
| 呼び出し規約 | cdecl |
| 入力の文字列 | `GlobalAlloc(0x40, 長さ)` の領域。受け取った DLL が `GlobalFree` する |
| 戻りの文字列 | 同じく `GlobalAlloc` の領域。NUL 終端はなく、ちょうど長さ分。本体がコピーしてから `GlobalFree` する |
| 長さ | 原則 `long *len`。呼ぶときは入力のバイト数、戻るときは結果のバイト数 |
| 長さの例外 | `load` の系統と `piro.dll` の `override2` は値渡しの `long len` |
| 文字コード | Shift_JIS のバイト列。変換はしない |
| 真偽値 | 1 バイト（AL）で返す |
| 何も返さない場合 | NULL。`piro.dll` のイベント関数は NULL を返し、本体は無視する |

SHIORI/2.0 の `request(HGLOBAL, long*)` と同じ受け渡しで、既存の Windows DLL エミュレーターの仕組みをそのまま使える。

## 3. `shiori.dll`

### 3.1 関数

| 関数 | 宣言 | 動作 | 確度 |
|---|---|---|---|
| `construct` | `BOOL construct(void)` | 内部の表を作る。名前の既定値を入れる | 確定 |
| `load` | `BOOL load(HGLOBAL dir, long len)` | `dir` は DLL のあるフォルダ（末尾に `\`）。辞書を読む | 確定 |
| `destruct` | `BOOL destruct(void)` | 解放 | 確定 |
| `setupnametable` | `BOOL setupnametable(const char *sakura, const char *kero, const char *friend)` | NUL 終端の文字列 3 本。`HGLOBAL` ではない | 確定 |
| `getaistate` | `HGLOBAL getaistate(long *len)` | `N,m,k,d,e,S` の 6 個の 10 進数。語の総数、品詞別の語数、連想の総数 | 確定 |
| `getaistringrandom` | `HGLOBAL getaistringrandom(long *len)` | 無作為な語を起点に 1 文を作る | 確定 |
| `getaistringfromtargetword` | `HGLOBAL getaistringfromtargetword(HGLOBAL word, long *len)` | 指定した語を起点に 1 文を作る | 確定 |
| `getword` | `HGLOBAL getword(HGLOBAL kinds, long *len)` | `kinds` は品詞の接頭辞のカンマ区切り（`\ms` など）。一致する語を無作為に 1 つ返す | 確定。空白のエスケープの向きは推定 |
| `getdms` | `HGLOBAL getdms(long *len)` | 名詞と動詞を助詞でつないだ短い句を作る | 確定。語の並び順は推定 |
| `getmatchword` | `HGLOBAL getmatchword(HGLOBAL text, long *len)` | 入力文に含まれる辞書の語を列挙する | 確定 |
| `getaistring` | `HGLOBAL getaistring(void)` | 長さを返さない旧い形。本体は使っていない | 確定 |
| `getversion` | `HGLOBAL getversion(long *len)` | `SHIORI/1.1`。phase 37.52 から | 確定 |
| `getresponse` | `HGLOBAL getresponse(HGLOBAL sentence, long *len)` | 入力文への応答を返す。phase 37.52 から | 確定 |
| `getimpression` | `HGLOBAL getimpression(HGLOBAL sentence, long *len)` | 同じ形で別の応答表を使う。phase 37.52 の本体は取得するだけで呼ばない | 確定 |

`getmatchword` の戻りは版で違う。phase 35 は `語,語,語`。phase 37.52 は `語`＋バイト値 1＋`品詞行`＋CRLF の繰り返し。

[原典の SHIORI/1.1](http://usada.sakura.vg/contents/shiori.html) は `getresponse` の第 2 引数を C では `long len`、Pascal では `var len` と書いている。実装はポインタ渡しで、Pascal の宣言と一致する。

### 3.2 `getresponse` の流れ

1. 入力文に含まれる辞書の語を `getmatchword` と同じ処理で集め、1 つを無作為に選んで話題にする。
2. 文末から記号を取り除きながら、笑い・感嘆・疑問の印を拾う。
3. 文末を `aiw.dat` の語尾の表と照らし、同意・伝聞・自己完結・疑問・命令のどれかに分ける。
4. 種別ごとの定型文に、話題の語と辞書から引いた語をはめて返す。末尾に `\e` を付ける。

流れは確定。各分岐がどの種別に当たるかは、定型文の内容からの推定。

### 3.3 ランダムトークの文生成〔確定・Swift 実装済み。元の DLL の出力と照合済み〕

- **文型は DLL のコードの中にある**。phase 35 は番号 0〜215 のうち 199 個、phase 37.52 は 0〜227 のうち 210 個（同じ番号で同一 144、変更 54、新規 12、削除 1）。`ais.dat` は文型ではなく、8 個の文型が 1 か所に差し込む台詞の断片。
- **乱数**は `RandInt(n) = Round(random() × (n − 1))`。両端の値は出る確率が半分になる。
- **文型の番号**は、`RandInt(2)` が 0 なら `RandInt(22) × 10 + RandInt(11)`、1 なら `RandInt(12) × 10 + 100 + RandInt(11)`。215 を超える番号と欠番 17 個は引き直す。品詞による選び分けはない。
- **連想の列**：起点の語から、辞書の 2・3・4・6 行目の語へ無作為に飛び、既出の語・未知の語・行き止まりまでたどる。4 つの行は対等で、文中の位置とは対応しない。要素 `-` は読み込み時に捨てる。未知の語の品詞は `\mz`、`=語` の参照は 1 段だけ解く。
- **語の取り出し**：文型の各スロットが品詞を指定する。照合は品詞行への部分一致。連想の列に一致する語があればそれを使って列から消し、無ければ辞書全体から無作為に引く（このときは使用済みの語を除かないので、同じ語が再び出ることがある）。
- **起点を決めた直後に、毎回 `randomize(GetTickCount())` で種を入れ直す**。同じ文を再現するには、そのときの値が要る。
- **共通の後処理**：うにゅう側の発話が無く、文型が許可している場合だけ `\w8` と 1 語を足す。`RandInt(20)` が 1・2・5 のときに突っ込みを付ける。最後に `\e`。返す直前に、半角の空白をすべて `\` と空白の 2 文字に置き換える。
- 名前 3 つ（さくら、うにゅう、ぷちこ）は定型句の間につなぐだけ。5 行目のフラグは phase 35 で `\like` との一致だけを見ており、実辞書では効かない。phase 37.52 では参照されない。

文型ごとのスロットの構造と定型句の表は、元の台詞を含むため解析拠点だけに置く（`C:\RE\repo\notes\niseharuna_sentence_generation.md` ほか）。

**Ourin での持ち方（2026-12-14 決定・実装）**　文型と定型句は Ourin に同梱せず、利用者の手元の `data/shiori.dll` から読み込み時に取り出す。DLL は実行もエミュレートもしない。

- `NiseHarunaSentenceProgram`：文生成関数の機械語を静的に読み、「語を取る・連結する・乱数で分岐する」という文の並びへ直す。Delphi が出す範囲の x86 命令だけを解釈する小さな逆アセンブラ（`NiseHarunaX86Decoder`）、レジスタとスタックを記号として追う持ち上げ、後支配木による `if`／`switch`／`loop` への組み直しからなる。知らない命令や呼び出しが 1 つでもあれば失敗にする（推測で補わない）。取り出しは 1 回 20 ミリ秒ほどで、結果はメモリ上にだけ持つ。
- 対応するのは `shiori.dll` の SHA-256 が一致する 2 版だけ。それ以外は `unknownVersion` で断る。

  | 版 | SHA-256 |
  |---|---|
  | phase 35 | `ab26eae0aa69e563158cf07159485e1616af6fcdc32bc6bfb2ec7e687d35391e` |
  | phase 37.52 | `d6f188320aa2b5ba298e37462d0def5a66bf7a3d38448d7ab1405609247001b4` |

- `NiseHarunaSentenceGenerator`：取り出した文型を解釈して 1 文を作る。文字列は CP932 のバイト列のまま扱う（元実装の `Copy`・`Pos`・`Right` がバイト単位のため）。乱数は `mai.dll` と同じ旧 MT19937（`NiseHarunaMersenneTwister`）。活用の補助関数（否定・過去・受け身など 14 個）は語尾のバイト列だけを見る元の規則をそのまま書いた。
- 入口は `NiseHarunaDistribution.sentenceGenerator()`。辞書は `ai0.dat`〜`ai9.dat`（`ai0.dat` がないときだけ `ai.dat`）、`ais.dat`、phase 37.52 では `ai10.dat` を読む。
- 確認できたこと：取り出した文型は解析時の Python の結果と 2 版とも完全に一致（文型 199／210、定型句 1064／1153、変換表 80＋80）。生成結果は Python の参照実装と、同じ種で 2 万文ずつ（全文型を網羅）、起点語の指定あり・種の入れ直しありを含む 6 条件でバイト単位に一致。
- 元の DLL との照合（2026-12-14）：下の「元の DLL との照合」のとおり、2 版とも全行が一致した。

**文生成以外の関数（2026-12-14 実装）**　同じ `NiseHarunaSentenceGenerator` に置いた。連想の列と語の取り出しを文生成と共有するため。

| 元の関数 | Swift | 備考 |
|---|---|---|
| `getaistate` | `aiState()` | 実辞書で phase 35 が `920,532,92,246,51,1039`、phase 37.52 が `973,542,105,274,53,857` |
| `getword` | `word(kinds:)` | |
| `getdms` | `dms()` | |
| `getmatchword` | `matchWord(_:)` | 版で書式が違う（§3.4） |
| 文末の分類 | `classify(_:)` | 語尾は `aiw.dat`（`NiseHarunaSentenceEndings`） |
| `getresponse` | `response(to:)` | phase 37.52 のみ。phase 35 では `responseUnavailable` |
| `getimpression` | `impression(of:)` | 同上 |

- 応答の定型句 67 個（助詞と、入力文の末尾に探す語を含む）も同梱せず、DLL から位置を指定して読む（`ResponsePhrase`）。分岐の流れは Swift で書いた。
- 不具合と見られる挙動（§3.5）は既定で再現する。`reproducesResponseQuirks = false` にすると、応答の先頭に一致語の一覧が残らなくなる。6 択で分岐が 5 つしかない点はどちらでも元のまま。
- 確認できたこと：Python の参照実装と、2 版・2 種の種で出力がバイト単位に一致（phase 37.52 は入力文 137 個に応答と感想を 12 回ずつで 4,037 行、文末の種別 6 種すべてを含む。phase 35 は 637 行）。元の DLL とも一致した（下記）。

**元の DLL との照合（2026-12-14）**

`shiori.dll` と `mai.dll` の機械語を CPU エミュレーター（Unicorn 2.1.4、x86-32）で動かし、同じ入力を与えた Swift 実装（`NiseHarunaDistribution.sentenceGenerator`）の出力とバイト単位で比べた。乱数は `mai.dll` の `randomize(種)` で初期化し、`GetTickCount` は呼ばれるたびに決まった数列を返す。Swift 側も同じ種と数列を使う。辞書は DLL 自身が暗号化されたファイルから読む。

| 条件 | phase 35 | phase 37.52 |
|---|---|---|
| `getaistringrandom`（12 時） | 20,000 文 一致 | 20,000 文 一致 |
| 同（3 時、22 時） | 各 3,000 文 一致 | 各 3,000 文 一致 |
| 同（`setupnametable` で名前を差し替え） | 3,000 文 一致 | 3,000 文 一致 |
| `getaistringfromtargetword`（辞書の語 150 個と辞書にない語 5 個、各 20 回） | 3,100 文 一致 | 3,100 文 一致 |
| `getaistate`、`getword`（品詞 5 種 × 50）、`getdms` × 300、`getmatchword`（入力文 137 個） | 689 行 × 種 2 通り 一致 | 下の行に含む |
| 上に加えて `getresponse`・`getimpression`（入力文ごとに各 12 回） | 関数なし | 4,001 行 × 種 2 通り 一致 |

- これで確かめられたこと：文型の取り出し、連想の列、語の取り出し、活用の補助、`RandInt` の丸め（偶数丸め）と乱数の範囲、`GetTickCount` で種を入れ直す位置と回数、辞書の復号、`getresponse` の不具合と見られる挙動（既定で再現する側）。
- 照合の限界：
  - Windows API はハーネスが代わりに応える。`CompareStringA`（大文字と小文字を区別しない比較。1 文あたり約 19 回）は、文字コード順と ASCII・全角英字の大文字小文字の同一視で近似した。実機の照合順序そのものではない。この照合の範囲では、大文字小文字だけが違う語の一致は 1 回も起きていない。
  - 時刻は固定値（3 通り）、名前は 2 通りだけ。
  - `sakura.exe` の側は §9 の「元の本体との照合」で別に確かめた。
- ハーネスはリポジトリに入れていない（開発時の作業領域にあり、配布物のパスを与えて動かす）。最初の版は `VirtualAlloc` の番地指定の予約を常に成功させていたため、Delphi のメモリ管理が壊れて 7,000〜10,000 文で止まった。番地指定の予約を失敗させると最後まで動く。

### 3.4 `getword`・`getdms`・`getmatchword`・`getaistate` の細部〔確定〕

- `getword`：指定した品詞のどれかが品詞行に部分一致する語を引く。抽選は `Round(random() × (総数 − 2))` で、最後の語は引かれない。一致するまで上限なく引き直す。返す語の空白は `\` と空白に置き換える。
- `getdms`：`RandInt(2)` の後、名詞（`\ms,\mz`）、動詞（`\dn` か `\dw`）、名詞（`\ms`）の順に引き、「名詞＋に／を＋動詞＋名詞」とつなぐ。動詞は、末尾が る・う・す・く・つ でなければ「する」を足す。
- `getmatchword`：バイト単位の部分一致。2 バイト文字の境界をまたいだ誤った一致も起きる。辞書の順に並べ、重複は除かない。
- `getaistate`：品詞は品詞行の先頭 2 バイトで分ける。phase 35 の実辞書では `920,532,92,246,51,1039`。phase 37.52 は 6 行目も数えるが、要素が 1 個の行を 0 と数える。

### 3.5 `getresponse` の文末の分類〔確定〕

- 文末から、空白、括弧、`・`、`‥`、`…`、`。`、`笑`、`！`、`？` を繰り返し取り除く。`笑` でビット 0、`？` でビット 1、`！` でビット 2 を立てる。半角の `!` と `?` は効かない。
- 残った文の末尾を `aiw.dat` の表と後方一致で照らす。順は同意（0）、伝聞（1）、自己完結（2）、疑問（3）、命令（4）、該当なし（5）。`？` があると伝聞と自己完結を飛ばす。
- 元の実装には不具合と見られる挙動が 2 つある。一部の分岐で、応答の先頭に内部の一覧（`語`＋バイト値 1＋`品詞`＋CRLF）が残る。6 択の乱数に対して分岐が 5 個しかなく、6 番目は `\e` だけになる。`getimpression` では起きない。互換実装で再現するかは未決。

### 3.6 版の判定（phase 37.52 の本体）〔確定〕

1. `getversion` を呼ぶ。関数が無ければ `SHIORI/0.0` とみなす。
2. 1.0 以上なら従来の 10 関数を使う。1.1 以上なら `getresponse` と `getimpression` も使う。
3. 1.1 未満の栞に会話が来たときは、DLL を呼ばずに定型の応答を返す。

## 4. `piro.dll`

台本を持ち、キーで引かせる。本体は「いつ、どのキーを引くか」を決める。

| 関数 | 宣言 | 動作 | 確度 |
|---|---|---|---|
| `getversion` | `HGLOBAL getversion(long *len)` | `PIRO/1.0` | 確定 |
| `load` | `BOOL load(HGLOBAL text, long len)` | `text` は `フォルダ`、整数、整数を CRLF で区切った 3 行。整数はウィンドウのハンドル | 確定。ハンドルである点は推定 |
| `unload` | `void unload(void)` | ニュースの読み位置を保存して解放 | 確定 |
| `getscript` | `HGLOBAL getscript(HGLOBAL key, long *len)` | 台本を引く。規則は §7.3 | 確定 |
| `getprofile` | `HGLOBAL getprofile(long *len)` | プロフィールの文章 | 確定 |
| `getdescript` | `HGLOBAL getdescript(long *len)` | 名前などの設定。規則は §7.6 | 確定 |
| `getnews` | `HGLOBAL getnews(long *len)` | `news.dat` の次の行を返し、読み位置を進める | 確定 |
| `getsongresponse` | `HGLOBAL getsongresponse(HGLOBAL song, long *len)` | 曲名に応じた台本 | 確定 |
| `override2` | `BOOL override2(HGLOBAL text, long len)` | 台本の表に行を追加する。本体はプラグインの定義を渡す | 確定 |
| `onsecondchanged` | `HGLOBAL onsecondchanged(long *len)` | 同梱版は何も返さない | 確定 |
| `onminutechanged` | `HGLOBAL onminutechanged(long *len)` | `timing.dat` の予定を照合し、一致した台本を返す | 確定 |
| `onmouseclick` | `HGLOBAL onmouseclick(HGLOBAL button, long *len, int x, int y)` | `button` はボタン番号の 10 進文字列。同梱版は何も返さない | 確定 |
| `onmousemove` | `HGLOBAL onmousemove(HGLOBAL reserved, long *len, int x, int y)` | 同上 | 確定 |
| `onmousewheel` | `HGLOBAL onmousewheel(HGLOBAL reserved, long *len, int a, int b, int c)` | 同上。3 つの整数は回転量と座標 | 確定。整数の意味は推定 |
| `onfiledrop` | `HGLOBAL onfiledrop(HGLOBAL path, long *len)` | 同上 | 確定 |

同梱の `piro.dll` では、マウスとドロップの 4 関数は何もしない。なでる・つつくへの反応は、本体が当たり判定を数えて `getscript` でキーを引いている（§6.3）。

## 5. そのほかのモジュール

### 5.1 `makoto.dll`〔確定〕

| 関数 | 宣言 | 動作 |
|---|---|---|
| `load` | `BOOL load(HGLOBAL dir, long len)` | 言い換えの表を読む |
| `execute` | `HGLOBAL execute(HGLOBAL script, long *len)` | 台本を `\h` と `\u` の区間に分け、`\h` 側に表 0、`\u` 側に表 1 の置換をかけて返す |
| `unload` | `BOOL unload(void)` | 何もしない |

表は `makoto0.lst`・`makoto1.lst`（平文、1 行に `置換前,置換後`）と、同名の `.ddt`（暗号化）。表示される台本は、必ず `execute` を通る。

### 5.2 プラグイン（ヘッドラインセンサー）〔確定〕

| 関数 | 宣言 | 動作 |
|---|---|---|
| `getversion` | `HGLOBAL getversion(long *len)` | `HEADLINE/1.0` |
| `load` | `BOOL load(HGLOBAL dir, long len)` | 何もしない |
| `execute` | `HGLOBAL execute(HGLOBAL path, long *len)` | `path` は本体が取得して保存した HTML のファイルパス。サイトごとの目印で見出しを抜き、CRLF 区切りで返す |
| `unload` | `BOOL unload(void)` | 何もしない |

- 本体は先頭 8 文字が `HEADLINE` のものだけをプラグインとして扱う。
- 接続先と台詞は DLL と同名の `.ddt`（または平文の `.txt`）にある。読むのは本体で、内容を `piro.dll` の `override2` へ渡す。
- phase 35 は起動時に読み込んで常駐させる。phase 37.52 は実行のたびに読み込んで解放する。
- 同梱の 20 本は 2001 年当時のサイトの HTML に合わせた抜き出しで、現在は動かない。

### 5.3 `mai.dll`〔確定〕

| 関数 | 宣言 | 動作 |
|---|---|---|
| `random` | `double random(void)` | Mersenne Twister。0〜1 の実数 |
| `randomize` | `void randomize(unsigned long seed)` | 種の設定 |
| `getmd5` | `HGLOBAL getmd5(const char *text, long *len)` | 小文字 16 進 32 文字。phase 37.52 から |

利用側は `Round(random() × (n − 1))` で 0〜n−1 の整数にする。`piro.dll` の `countN`（§7.3）だけは Delphi の乱数を使う。

### 5.4 `ayu.dll`〔確定〕

`int execute(const char *host, char **localStr, char **serverStr, time_t *localTime, time_t *serverTime, int setClock)`

SNTP（UDP 123 番）で時刻を取り、`setClock` が 1 なら時計を合わせる。Ourin では時計を変更しないので、実装しない候補。

### 5.5 画像の DLL

- `kano.dll`（phase 37.52）：`HGLOBAL load(HGLOBAL png, long *len)`。PNG のバイト列を受けて BMP のバイト列を返す〔確定〕。
- `sakura.dll`（phase 35）：ファイルを読み、復号し、画像として展開して共有メモリへ載せる。4 関数の引数は未調査。
- Ourin は PNG を自前で読めるので、どちらも呼ぶ必要はない。

## 6. 本体の動き

### 6.1 起動と終了〔確定〕

起動の順序：

1. プラグインを走査する。
2. `shiori.dll` を読み、`construct`、`load` の順に呼ぶ。
3. `makoto.dll` の `load`。
4. `piro.dll` の `getversion`、`load`、`override2`。
5. `getdescript` で名前を得て、`shiori.dll` の `setupnametable` へ渡す。
6. `getscript` で起動の台本（`#bootup` に時間帯を付けたキー）を引いて表示する。

5 と 6 の前後関係は推定。終了はプラグイン、`makoto.dll`、`piro.dll`、`shiori.dll`（`destruct`）の順に解放する。

### 6.2 タイマー（1 秒ごと）〔確定〕

上から順に調べ、最初に該当したものだけを実行する。

1. `onsecondchanged` が台本を返したら表示する。
2. 分が変わっていれば `onminutechanged`。
3. 時が変わっていれば `#timemessage <時>` を引く。
4. 起動からの経過時間の台本、ヘッドラインの巡回、メールの確認。
5. ランダムトーク。設定値を上限とする乱数が 0 になったときに発話し、`getaistringrandom` と `getaistringfromtargetword` を半々で使う。後者は、ニュース・ヘッドライン・SSTP の GIVE から `getmatchword` で集めた話題の語（最大 8 個）から 1 つを選ぶ。

### 6.3 マウス〔確定〕

当たり判定は `surface*s.dat` の 3 つの矩形（§7.5）。

| 部位 | 条件 | 引くキー |
|---|---|---|
| 頭 | 矩形内の移動が 0x30 回たまる | `#headattack` |
| 顔 | 矩形内をダブルクリック（それ以外の場所のダブルクリックはメニュー `#mainmenu`） | `#faceattack` |
| 胸 | 矩形内の移動が 0x30 回たまる | `#bustattackhalf` |
| 胸 | 矩形内の移動が 0x80 回を超える | `#bustattack` |

判定は `左 < x < 右` かつ `上 < y < 下`。境界は含まない。頭の回数は反応すると 0 に戻り、矩形を外れても戻らない。胸の回数は `#bustattack` で 0 に戻り、毎秒 2 ずつ減る。

### 6.4 メタ文字列の展開〔確定〕

台本の中の `%` で始まる語を、表示の前に本体が置き換える。

| 語 | 置き換え |
|---|---|
| `%ms`、`%mz`、`%mc`、`%mh`、`%mp`、`%mt`、`%me` | `getword` に対応する品詞（`\ms` など）を渡した結果 |
| `%m?` | `getword` に `\m` を渡した結果 |
| `%dms` | `getdms` の結果 |
| `%keroname`、`%selfname`、`%selfname2`、`%songname`、`%screenwidth`、`%screenheight` | 設定と環境の値 |

この品詞の体系は、SHIORI/2.0 の `GET Word` の `Type` と同じ。Ourin の組み込み語彙（`Ourin/Resources/SakuraScriptLexicon.json`）の 10 キーのうち、`ml` を除く 9 個がこの時期の本体に現れる。

### 6.5 SSTP〔確定〕

| メソッド | phase 35 | phase 37.52 |
|---|---|---|
| SEND | 台本をメタ展開し、`\e` を補って表示する | 同じ |
| GIVE | 文書を行に分け、`getmatchword` で話題の語を集める | 同じ |
| COMMUNICATE | `getmatchword` で語を探し、本体の中の定型文で応える | 文全体を `getresponse` に渡し、戻りを表示する |

利用者の会話の入口は COMMUNICATE だけ。応答のステータスは `SSTP/1.0` で、400、408、409、503、541（ブラックリスト）がある。

### 6.6 台本のタグ

台本に現れるタグは `\h`、`\u`、`\sN`、`\n`、`\wN`、`\e`、`\c`、`\t`、`\x`、`\q0[…][…]`、`\z`、`\*`、`\v`、`\8[ファイル名]`。`\` の直後に空白を置くと、空白そのものを表す。Ourin のパーサーとの照合はまだ行っていない。

## 7. データの形式

### 7.1 暗号化〔確定〕

方式は 1 つだけ。Delphi の乱数列との XOR で、種はファイルサイズに倍率を掛けた値。

```
seed = (ファイルサイズ × 倍率) mod 2^32
各バイトについて:
    seed = (seed × 0x08088405 + 1) mod 2^32
    出力 = 入力 XOR (seed >> 24)
```

| 倍率 | 対象 | 確度 |
|---|---|---|
| 1 | `data/*.dat`、`data/*.dap` | 確定 |
| 3 | `profile/*.dat` | 確定 |
| 4 | `plugin/*/*.ddt`、人格フォルダの `.ddt` | 確定 |
| 4 | `.ddp`（PNG）、`.ddw`（WAV） | コード |
| 2 | 拡張子が `.db` で始まる画像。phase 35 の `sakura.dll` だけ | コード |

- ヘッダーもチェックサムもなく、復号しても大きさは変わらない。同じ操作で暗号化もできる。
- 拡張子の比較は大文字と小文字を区別する〔コード〕。
- 平文のまま読むもの：`surface*r.dat`、`surface*s.dat`、`runonce.dat`、`updates.dau`、`makoto*.lst`、`balloon/` 配下。

### 7.2 画像〔確定〕

- `.dap` を復号すると PNG になる。アルファも透過色の指定もない。
- 左上の画素と同じ色が透過になる。同梱のサーフェスは 305×400 の 24 ビット。
- 読み込みは `data\surface\surfaceN.dap`、無ければ `data\surfaceN.dap`。N は 0〜255。
- 人格フォルダでは `.ddp`、`.bmp`、`.png`、`.jpg` の順に探す〔コード〕。

### 7.3 台本（`script.dat`、`script0.dat`〜`script7.dat`、`.ddt`）〔確定〕

```
[SAKURA]            先頭の識別行。読み込み時に捨てる
                    空行は区切り
#キー               # で始まる行がキー。空白を含んでよい
値                  次の行から、空行か # の行の手前までを区切りなしでつないだものが値
#別のキー
count6              値が count と数字なら、キーの後ろに 0〜5 の乱数を付けて引き直す
#別のキー0
…
```

- キーは `#` を含めた完全一致で、大文字と小文字を区別する。最初に一致した行を使う。
- 見つからなければ、キーに ` etc` を付けて引き直す。この引き直しは 1 回の検索につき 1 度だけで、`countN` で作ったキーが無い場合にも効く。` etc` で引いた先が `count` でも、そこからは引き直さず何も返さない。
- キーが最後の行にあると、何も返さない（` etc` も試さない）。
- キーの直後の 1 行は、空行でも `#` で始まる行でも、無条件に値へ入る。空行か `#` の行で打ち切るのは 2 行目から。
- `count` の判定は、値が `count` で始まり全体が Shift_JIS で 8 バイト以下のとき。後ろが数として読めなければ何も返さない。先頭の空白と `$` の 16 進は受ける。
- 人格フォルダに `script.txt`（平文）か `script.ddt` があれば、先頭側に足されて優先される。
- プラグインの `.ddt` も同じ構文で、キーにプラグインの名前が付く（`#<名前> sitename`、`#<名前> url` など）。

### 7.4 予定・ニュース・曲

| ファイル | 形式 | 動作 |
|---|---|---|
| `timing.dat` | `[SAKURA]` の後、1 行に `年,月,日,時,分,台本`。−1 は任意 | 毎分照合する。一致した行を消して、暗号化して書き戻す。実行中に変わるファイル |
| `news.dat` | `[SAKURA]` の後、1 行に台本 1 つ | 順番に 1 回ずつ使う。読み位置は `profile\piro.dat` の `newscounter` |
| `song.dat` | `#` で始まる見出しと、次の行の台本〔コード〕 | 曲名を見出しに部分一致させる |
| `profile.dat` | 自由な文章 | `%aistate%` などを本体が置き換える |

同梱の `song.dat` には `#` の行がなく、読み込み側のコードでは一致しない。旧い形式のまま残ったものと推定。`message.dat` はどのモジュールからも参照されていない。

### 7.5 当たり判定とウィンドウの形

- `surface*s.dat`〔確定〕：平文で 3 行。各行は `左,上,右,下`。順に頭、顔、胸。ファイルが無ければ判定なし。
- `surface*r.dat`〔確定〕：Win32 の `RGNDATA`（32 バイトのヘッダーと矩形の列）。画像の透過でない部分の形のキャッシュで、10 枚について画像から作った形と画素単位で一致した。Ourin は読まずに画像から作ればよい。
- `surface*a.dat`〔コード〕：アニメーション。`{k}interval`（`sometimes`、`always`、`runonce`）と `{k}patturn{j}`（`サーフェス番号,待ち,overlay`）。綴りは原文のまま `patturn`。ファイルが無いときは、サーフェス N に対して N×10+100 と N×10+101 を使う瞬きが既定になる。
- `surface*f.dat`〔コード〕：`offsetx` と `offsety`。用途は未確認。

### 7.6 設定

- `descript.txt`〔コード〕：`キー,値`。キーは `name`、`name2`、`keroname`、`friendname`、`mbxoffset`、`mbyoffset`、`mbuxoffset`、`mbuyoffset`、`iconfilename`。ファイルが無いときの既定値を `piro.dll` が持つ。
- `profile/*.dat`〔確定〕：`キー,値`。値を設定するときは既存の行を消して先頭に入れる。`profile\surface.dat` は `surfaceN,CRC`。
- `balloon/<名前>/descript.txt`（phase 37.52）〔確定〕：平文。`name`、`sakura.left.offsetx` などの位置、`fontcolor.r`・`.g`・`.b`、`shadowcolor.*`、`maskmethod`、`maskcolor.*`、`cursor`。画像は `balloons0.png`、`balloonk0.png`、`arrow0.png`、`online.png`、`sstp.png` など。

### 7.7 辞書

主辞書（`ai0.dat`〜`ai9.dat`、`ai0.dat` が無いときだけ `ai.dat`）は、1 語が 17 行の固定レコード〔確定〕。

| 行 | 内容 | 確度 |
|---|---|---|
| 0 | `#` と見出し語 | 確定 |
| 1 | 品詞のタグ。`\m` で始まるものが名詞、`\k` が形容詞、`\d` が動詞。`=語` は別の語への参照 | 確定 |
| 2〜4 | カンマ区切りの連想語 | 確定。各行の意味は推定 |
| 5 | 文字列のフラグ | 推定 |
| 6 | カンマ区切りのリスト | 推定 |
| 7〜16 | 空 | 確定 |

- `ais.dat`：1 行に 1 つの句。別の表に入る。使い方は未解析。
- `ai10.dat`（phase 37.52）：主辞書と同じ形の別の辞書。`getmatchword` が合わせて検索する。
- `aiw.dat`（phase 37.52）：`#doui`、`#denbun`、`#jikokanketsu`、`#gimon`、`#meirei` の見出しごとに語尾を並べる。`getresponse` の文型の判定に使う。

### 7.8 更新一覧（`updates.dau`）〔確定〕

- 平文で、1 行に `ファイル名,数値,数値,数値,CRC`。
- 2〜4 列目は日付ではなく、3 要素の版番号として順に整数で比べる。
- 5 列目は CRC-16（反射型、多項式 0x8408、初期値 0xFFFF、最終の XOR なし）。暗号化されたままのファイルに対して計算する。
- 同梱の一覧は 13 行のうち 10 行の CRC が手元のファイルと合わない。一覧が古い版のものと推定。

## 8. phase 35 と phase 37.52 の違い

| 項目 | phase 35 | phase 37.52 |
|---|---|---|
| 栞の版 | 判定なし | `getversion` で判定 |
| 会話 | `getmatchword` と本体の定型文 | `getresponse` |
| `getmatchword` の戻り | `語,語` | `語`＋バイト値 1＋`品詞`＋CRLF |
| 栞のデータ | 主辞書と `ais.dat` | `ai10.dat` と `aiw.dat` が加わる |
| プラグイン | 起動時に読んで常駐 | 実行のたびに読んで解放 |
| 画像 | `sakura.dll` が読み込みと復号を行う | 本体が復号し、`kano.dll` は PNG を BMP に変えるだけ |
| バルーン | 本体に内蔵 | `balloon/<名前>/` の画像と `descript.txt` |
| 暗号化 | — | 方式も倍率も同じ |

## 9. Ourin での実現方針（案）

解析の結果から見える分担を書く。2026-12-14 時点で実装済みなのは、データの読み込みの一部（復号、サーフェス画像と透過、台本の表と検索、当たり判定、`キー,値` の設定）と、`shiori.dll` の全関数（ランダムトークの文生成と応答。§3.3）で、`Ourin/NiseHaruna/` にある。ゴーストとして表示する経路にもつないだ（下の「取り込みと起動」）。

検証は `OurinTests/NiseHarunaTests`（読み込み）、`OurinTests/NiseHarunaSentenceTests`（文型の取り出しと文生成）、`OurinTests/NiseHarunaGhostTests`（取り込みと起動）。実物で確かめる場合は、展開済みのフォルダを環境変数で渡す。phase 37.52 は差分配布なので、phase 35 のフォルダに差分を上書きしたものを渡す。

```sh
TEST_RUNNER_OURIN_NISEHARUNA_P35_DIR=<phase 35 の sakura.exe のあるフォルダ> \
TEST_RUNNER_OURIN_NISEHARUNA_P3752_DIR=<phase 35 に 37.52 の差分を上書きしたフォルダ> \
  xcodebuild -project Ourin.xcodeproj -scheme Ourin -destination 'platform=macOS' \
  test -only-testing:OurinTests/NiseHarunaTests -only-testing:OurinTests/NiseHarunaSentenceTests \
  -only-testing:OurinTests/NiseHarunaGhostTests
```

**取り込みと起動（2026-12-14 実装）**

- **取り込み**（`NiseHarunaGhostInstaller`）：`sakura.exe` のあるフォルダを Ourin で開く（アプリに渡す、または NAR を選ぶ画面でフォルダを選ぶ）と、`<保存先>/ghost/niseharuna/` を作って起動する。元のフォルダは変えない。同じ名前のフォルダが既にあれば上書きせず、それを起動する。phase 37.52 は差分配布なので、phase 35 に差分を上書きしたフォルダを渡す。

  | 置くもの | 中身 |
  |---|---|
  | `niseharuna/` | 配布物の写し（暗号化されたまま） |
  | `ghost/master/descript.txt` | 名前（配布物に平文の `descript.txt` があればその値、なければ既定の 偽春菜／さくら／うにゅう）と、目印の `shiori,niseharuna.dll`（実体のないファイル名） |
  | `shell/master/surfaceN.png` | 復号しただけの PNG。透過は Ourin の表示側が左上の画素の色で行う |
  | `balloon/` | バルーンの絵。phase 37.52 は `balloon/<名前>/` の PNG（`classic` を優先）、phase 35 は `data/balloon*.dap` を復号したもの。画像の名前は今のバルーンと同じ。`fontcolor.*` は `font.color.*` に直す |
  | `shell/master/surfaces.txt` | 当たり判定。部位は `Head`・`Face`・`Bust`。元は 4 辺とも境界を含まないので、左上を 1 画素詰めて書く |

- **実行系**（`NiseHarunaShioriRuntime`）：目印の名前と配布物の写しの両方があるゴーストにだけ選ばれる。プロセスの中で動き、DLL は呼ばない。元の本体（phase 35 の `sakura.exe`）の該当箇所を読んで合わせた（2026-12-14）。

  | Ourin のイベント | 動作（元の本体の根拠） |
  |---|---|
  | `OnBoot` | 先頭に `\1\s[10]\0` を足して相方を出す（Ourin は台本で触れるまで相方の窓を作らない）。本体の乱数 `MaiRandom(4)` が 3 なら `#bootup biorhythm check`、それ以外は `#bootup` ＋時間帯（20〜23 時 `early night`、0〜3 時 `night`、4〜6 時 `early morning`、7〜9 時 `morning`、ほか `etc`）。`night` と `early morning` を除き、前に `#o'clock` か `#date`（半々）と空行が付く（0x44b258） |
  | `OnClose` | `#terminate` ＋時間帯（起動と同じ分け方）の後ろに、必ず `#terminate plus` が続く（0x44b81c） |
  | `OnHourTimeSignal` | `#timemessage <時>`（24 時間、ゼロ埋めなし） |
  | `OnMinuteChange`（話してよいとき） | 機械の稼働時間（時間単位）が変わっていれば `#extimemessage header` ＋長さ別の台本（3 以下 `shortshort`、4〜6 `short`、7〜9 `middle`、10〜19 `long`、20 以上 `verylong`。正時は出さない）。そうでなければ、15・30・45 分を除き、`MaiRandom(aitalkseed) == 0` でランダムトーク（既定の 3 で、1 分あたり 1/4） |
  | `OnSecondChange` | 胸をなでた回数を 2 減らす |
  | `OnMouseMove` | 頭は 0x30 回目で `#headattack`、数え直す。胸は 0x30 回目で `#bustattackhalf`、0x80 回を超えると `#bustattack`、数え直す。矩形を外れても数は戻らない |
  | `OnMouseDoubleClick`（本体、左ボタン） | 顔の上なら `#faceattack`、それ以外は `#mainmenu header` ＋ `#mainmenu`（0x449da8） |
  | `OnChoiceSelect` | 選択肢の ID をキーとして台本を引く。空の ID は閉じるだけ、`http://` で始まる ID はブラウザーで開く（0x4420c8）。`#cancel` などに特別扱いはない |
  | `OnChoiceTimeout` | `#timeout alternate` |
  | `OnCommunicate` | phase 37.52 は `getresponse`（先頭に内部の一覧が残る不具合は、表示が壊れるので直した側を使う）。phase 35 は行ごとに `getmatchword` で語を探し、最初の語を定型句ではさんで返す。語がなければ別の定型句（0x4531f0）。定型句は利用者の手元の `sakura.exe`（SHA-256 が一致するもの）から位置を指定して読む |

  `MaiRandom(n)` は `Round(random() × (n − 1))` で、両端の値が出にくい。`MaiRandom(4)` が 3 になるのは 1/6。

- **メタ文字列**（0x44bd8c）：33 語を決まった順に、1 語ずつ台本全体で置き換える。順は `%screensizemessage`、`%ntpdiffsecond`、`%handlename2ch`、`%screenwidth`、`%screenheight`、`%selfname`、`%selfname2`、`%keroname`、`%friendname`、`%enemyname`、`%songname`、`%exh`、`%dms`、`%mc`・`%mh`・`%mp`・`%mt`・`%me`・`%ms`・`%mz`、`%m?`、`%o`（月）・`%d`（日）・`%h`（時）・`%m`（分）・`%s`（秒）、`%by`・`%bm`・`%bd`（起動ごとに乱数で決まる生年月日）、`%c`（呼び名）、`%0`（姓）、`%1`（名）、`%et`（冗談の経過時間）。長い語が先なので `%dms` は `%d` より、`%ms` は `%m` より先に効く。`%selfname` が先に置き換わるため `%selfname2` は「名前＋2」になる（元の不具合。そのまま）。辞書の語は出現ごとに引き直す。
  - Ourin で値を持たないもの：`%ntpdiffsecond` は 0、`%handlename2ch`・`%enemyname`・`%songname` は空。`%c` と `%1` は macOS の利用者名、`%0` は空（元は設定画面で入力する値）。
  - 元は `%o`・`%d`・`%h`・`%m`・`%s`・`%by`・`%bm`・`%bd` と `%et` の数を、桁数が奇数なら前に半角空白を足して埋め込む（`%exh`・`%screenwidth`・`%screenheight`・`%ntpdiffsecond` は足さない）。Ourin も同じにした。空白は表示されないが、足さないと `%` の直後の `%m` が 0 分のとき `%0`（姓）と読まれる。
  - `%et` の乱数（数と単位の 2 回）は、`%` の有無にかかわらず展開のたびに最初に引く。

- **タグ**（0x448830）：表示の前に、今の SakuraScript へ書き直す（`NiseHarunaShioriRuntime.translate`）。

  | 当時 | 書き直し | 当時の意味 |
  |---|---|---|
  | 台本の先頭 | `\0` を補う | 台本は必ず本体側から始まる |
  | タグの外の半角空白 | 取り除く | 無視される。`\ ` が空白 1 つ |
  | `\h`・`\u` | `\0`・`\1` | 話し手の切り替え |
  | `\sN`（1 桁） | `\s[N]` | 本体の番は本体のサーフェス N（画像がなければ 0）。相方の番は相方のサーフェス N+10（画像がなければ 10） |
  | `\qN[ID][題]` … `\z` | `\z` の位置で `\q[題,ID]\n` を並べる | 選択肢を覚え、`\z` で本体側のバルーンに 1 行ずつ描いて待つ |
  | `\j[キー]` | 両方のバルーンを消して、そのキーの台本に続ける。残りは捨てる | 台本を丸ごと差し替える |
  | `\j[http://…]` | `\![open,browser,…]` | ブラウザーで開く |
  | `\a` | 両方のバルーンを消して、ランダムトークに続ける。残りは捨てる | ランダムトークに差し替える |
  | `\x` | `\x` の後に両方のバルーンを消し、本体側へ戻す | 押されるまで待つ。続きは消してから本体側で始まる |
  | `\n`・`\wN`・`\c`・`\t`・`\*`・`\-`・`\v`・`\e` | そのまま | 今と同じ働き |
  | `\0`・`\1`・`\2`・`\3[…]`・`\8[…]`・`\9[…]`・`\l` | 取り除く | 状態表示、時計合わせ、プラグイン、音、壁紙、記録の複写。今の `\0`・`\1` とは意味が違う |
  | そのほかの `\X` | 文字として出す | 知らないタグは文字として描かれる |

- **元の本体との照合**（2026-12-14、phase 35）：`sakura.exe` を CPU エミュレーターで起動し、`shiori.dll`・`makoto.dll`・`piro.dll` の読み込みと 4 つのフォームの生成が済んだ時点で止めて、本体の関数を直接呼んだ。喋らせる処理（`messagesendbutton.Click`、0x44845c）の入口で止め、その時点の台本を Swift 実装の結果とバイト単位で比べた。乱数は 3 系統（`mai.dll`、本体の `Random`、`piro.dll` の `Random`）とも種をそろえた。

  | 対象 | 件数 | 結果 |
  |---|---|---|
  | `piro.dll` の `getscript`（全キー。キーごとに 300 回引いた結果の集合） | phase 35 519 キー、phase 37.52 372 キー | 全キー一致 |
  | メタ文字列の展開（0x44bd8c。台本の本文すべてと、33 語を網羅する合成の入力） | 463 | 全件一致 |
  | 起動（`bootupbuttonClick`、0〜23 時 × 12 通り） | 288 | 全件一致 |
  | 終了（`closebuttonClick`、同上） | 288 | 全件一致 |
  | 初回起動（`firstbootbuttonClick`） | 40 | 全件一致 |
  | ダブルクリックのメニュー（0x449da8、顔の外） | 40 | 全件一致 |
  | 時報（`timerTimer` で時が変わった場合） | 38 | 全件一致 |

  - この照合で見つけて直した Swift 側の違い（3 件）：数値の前の空白（上記。`%%m%` が 0 分のとき `% 0%` ではなく `%` になっていた）、`%et` の乱数を引く位置、起動の台本で前置きを本文より先に引く順。後の 2 つは乱数の消費の順だけの違いで、出る台詞の種類や確率は変わらない。
  - 照合していないもの：タグの解釈（1 文字ずつ描く処理で、画面が要る）、マウスの回数の集計、`OnMinuteChange` の経過時間・ニュース・ランダムトークの抽選、phase 35 の `COMMUNICATE`（SSTP の部品が要る）、`makoto.dll` の言い換え、phase 37.52 の `sakura.exe`（関数の位置を調べていない）。
  - エミュレーター上の本体は、進捗ウィンドウを出したあと自分で終了処理に入る（原因は未調査）。そのため、進捗ウィンドウを作る直前で止めて関数を呼んでいる。メッセージループには入っていない。
  - Win32 API は必要な分だけ代役を用意した（約 300 個。ウィンドウ・描画・通信は値を返すだけ）。ファイルは配布物のフォルダを読み取り専用で見せ、書き込みはメモリ上に留めた。

- **初回起動・予定・ニュース・話題の語**（2026-12-14 追加）：

  | Ourin のイベント | 動作（元の本体の根拠） |
  |---|---|
  | `OnFirstBoot` | `\t\c` ＋ `#firstboot`。元は設定 `profile\mainform.dat` の `firstboot` が真（既定）のとき、起動の台本をこれで置き換える（0x43a7f4）。配布物の写しに `firstboot,0` があれば応えず、通常の起動になる |
  | `OnMinuteChange` の先頭 | 予定（`timing.dat`）。1 行は `年,月,日,時,分,台本` で、5 つの数の絶対値が今と一致した行を `\v` ＋台本で実行し、同じ台本の行は以後実行しない。−1 は「任意」ではない（同梱の行はすべて 2000 年なので、実際には発火しない） |
  | `OnMinuteChange`（15・30・45 分） | ニュース（`news.dat`、あれば `news.ddt`、`news.txt` が置き換える）を 1 行ずつ順番に 1 回だけ読む。`\t\c`（phase 35 は続けて `\v`）＋その行。尽きたら黙る |
  | ランダムトークの抽選に当たったとき | `MaiRandom(2)` が 1 で話題の語があれば、無作為に選んだ語から文を作る（`getaistringfromtargetword`）。phase 35 は語と一言（`sakura.exe` から読む）を前に付ける |
  | SSTP GIVE | `Document` の文を行に分け、`getmatchword` で話題の語を拾う。新しい 8 個だけ残す。何も話さない。Ourin の SSTP 処理に、GIVE の `Document` を栞へ渡す 1 行を足した |

  ニュースの読み位置と実行済みの予定は、配布物の写しではなく、ゴーストの `ghost/master/profile/niseharuna.json` に保存する（元は `profile\piro.dat` と、`timing.dat` 自体の書き換え）。

- **バルーンの位置**：元の式をシェルの設定（`sakura.balloon.offsetxl` など）に直して書き出す。元は、本体のバルーンが「上端＝本体の上端＋70、左置きは左端＝本体の左端＋20−320」、相方のバルーンが「上端＝相方の下端−96−20、左端＝相方の左端−10−320」。数値は配布物の `descript.txt` の `mbxoffset` などがあればそれを使う。Ourin では、利用者が動かして保存したバルーンの位置があればそちらが優先される。

- **元の本体と違う点（未実装）**：
  - 相方の位置。元は本体が画面の右端（左端＝画面の幅−305）、相方が本体の左端から 64 画素左（本体と重なる）で、どちらも下端をそろえる。Ourin は本体を右端、相方をその左隣に重ねずに置く。
  - 時計合わせ（システムの時計を変える）、更新、メール、ヘッドライン、壁紙の取得、2ch の検出。通信先が現存しないか、システムの設定を変えるもの。
  - 音（`\8`）。同梱物に音声ファイルがなく、台本にも使われていない。
  - 文字送りの速さ（1 文字 50 ミリ秒、読点の後 +2、句点の後 +4）と、16 秒の選択肢の時間切れは Ourin の既定に任せている。
- **確認できたこと**：`NiseHarunaGhostTests` で、取り込み後の構成、実行系の応答、`GhostManager` を通した起動と当たり判定の名前を確かめた。実アプリ（試験用の保存先を指定）に phase 37.52 のフォルダを渡し、取り込み・設定の読み込み・305×400 のキャラクターウィンドウとバルーンウィンドウの表示までを確かめた。画面の目視（絵と台詞が正しく出ているか）は、画面収録の権限がなく未実施。

| 対象 | 方針 | 理由 |
|---|---|---|
| データの読み込み（復号、PNG と透過、当たり判定） | Swift で実装する | 形式が確定しており、単純 |
| `piro.dll` の台本の検索、`timing.dat`、`news.dat` | Swift で実装する | 規則が確定している。同梱の DLL のイベント関数は何もしない |
| `makoto.dll` の言い換え | Swift で実装する | `\h` と `\u` の区間ごとの置換だけ |
| `shiori.dll` のランダムトークの文生成 | Swift で実装済み。文型は利用者の手元の DLL から読み込み時に取り出す（§3.3） | 台詞をリポジトリに入れずに済み、実行時にエミュレーターが要らない |
| `shiori.dll` の `getresponse`、`getimpression`、`getword`、`getdms`、`getmatchword`、`getaistate` | Swift で実装済み。応答の定型句も DLL から読む（§3.3 の末尾） | 規則は解読済み（§3.2、§3.4、§3.5） |
| 本体の動き（タイマー、当たり判定の集計、メタ展開、起動の順序） | Ourin のイベントから当時のキーへ変換する層を作る | 既存の表示・バルーン・SSTP を使える |
| プラグイン 20 本 | 読み込みだけ対応し、実行は対象外 | 対象のサイトが現存しない |
| `ayu.dll` | 実装しない | システムの時計を変更する機能 |

エミュレーターで元の DLL を動かすのは、製品の経路では行わない（常駐の別プロセスが要るため）。開発時の突き合わせには使った（§3.3 の「元の DLL との照合」。利用者の了承を得て 2026-12-14 に実施）。

## 10. 未解決

1. 文生成と応答は、元の DLL の出力と一致した（2026-12-14、§3.3）。本体の台本の組み立ても phase 35 で一致した（§9）。残るのは `CompareStringA` を実機の照合順序で確かめることと、§9 の「照合していないもの」。
2. `getresponse` の不具合らしい挙動は、既定で再現し、切り替えで一部を直せるようにした（§3.3 の末尾）。表示経路につなぐときに既定をどちらにするかは未決。
3. phase 37.52 の文字列リストの実装と別名の解決の内部（未読）。
4. `piro.dll` の `load` に渡す 2 つの整数の使い道、`onmousewheel` の整数の意味。
5. 検体に実物がない形式：`surface*a.dat`、`surface*f.dat`、`.ddp`、`.ddw`、`.db?`、人格フォルダの構成。
6. `sakura.dll` と `tomoyo.dll` の関数の引数。
7. phase 37.52 の本体の細部。関数の対応が phase 35 と同じことまでを確かめ、逐条の追跡はしていない。
8. 起動時の順序の一部（§6.1 の 5 と 6）。
9. 元の本体を Windows 上で動かした画面とログとの突き合わせ。エミュレーターでの照合（§9）は台本の組み立てまでで、画面には出していない。
