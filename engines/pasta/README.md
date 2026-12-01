# Pasta for Ourin

Pasta v0.6.5の公式Rustソースから、固定されたCargo.lockを使ってmacOS用の `libpasta.dylib` をビルドします。付属の `pasta-shiolink` は公式の `shiori_get_api(3)` を、Ourinが使うSHIOLINKの `*L:`、`*S:`、`*U:` に接続します。1体につきプロセスを1つ起動します。 [Pasta v0.6.5](https://github.com/ekicyou/pasta/releases/tag/v0.6.5) [shiori4 ABI v0.1.1](https://github.com/ekicyou/shiori4/blob/c988bc107c5637ed547e38c156f04dfa430184b5/shiori4_abi/include/shiori4_abi.h)

macOS 13以降を対象とします。ビルドにはmacOSのclang++・SDKと対象アーキテクチャを備えたRust/Cargoが必要です。出力には2バイナリ、上流の固定情報、ビルド情報、ライセンスを含めます。`--archive` と `--abi-archive` で取得済みの固定ソースを使用できます。依存のシード済みCargoキャッシュがある場合は `--offline` を指定できます。

```sh
python3 engines/pasta/build.py --arch arm64 --output build/engines/pasta-arm64
python3 engines/pasta/test_shiolink.py build/engines/pasta-arm64
```

`--arch x86_64` でもそれぞれビルドできます。Apple Silicon上でIntel版を検証する場合は、テストに `--arch x86_64` を付けてRosettaを使います。プラグインからは `pasta-shiolink --library /絶対パス/libpasta.dylib` で起動します。指定するライブラリは物理的にブローカーと同じディレクトリに置きます。

公式ABIのv3モードはUTF-8固定です。ブローカーは応答をホスト側で確保・解放し、診断出力を標準エラーへ送ります。テストには自作の辞書を使い、2プロセスでの初期化・起動・終了、UTF-8、不正入力、EOFと明示的なアンロードを確認します。SHIORI/2.xとv4 ABIは公式Pasta v0.6.5の当該入口で未対応です。

ブローカーは公式ライブラリのABIを確認した後、辞書を読み込む前にmacOS Seatbeltを適用します。読み取り範囲は、物理ロード先から祖先の `ghost/master` をたどって求めたパッケージです。書き込みはロード先の物理ディレクトリに絞り、そこにPastaのプロファイルとキャッシュを保存します。パッケージ内の追加実行コードのマッピング、ネットワーク、別プロセスの起動を拒否します。試験では入れ子のロード先での保存と、同じ隔離ルールによる外部アクセスの拒否を確認します。
