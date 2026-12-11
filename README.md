![Banner](./.github/banner.svg)

# Ourin /  桜鈴

![Ourin Logo](logo/ourin_512x.png)

Macネイティブの伺かベースウェア

[公式サイト](https://furinlab.com/ourin/) · [使い方ガイド](https://furinlab.com/ourin/guide/) · [公開ドキュメント](https://furinlab.com/ourin/docs/) · [対応状況・互換性](https://furinlab.com/ourin/compatibility/) · [BOOTH（無料版・応援版）](https://furinlab.booth.pm/items/9050140)

開発版では、灯・ese-shiori・偽栞・忍・翡翠・結奈・美坂の7栞と、Perl を別途必要とする里珠 Proxy 接続を実装しています。これらの追加対応は公開配布版には未収録です（2026-10-25）。全機能・全ゴーストの互換性は保証していません。MiyoJS は実エンジンと最小辞書、里珠は公式 echo サンプルで確認済みで、MiyoPreview や里珠の配布ゴースト全体は未確認です。

Development builds implement seven additional engines—Akari, ese-shiori, Nise-shiori, Shino, Hisui, Yuhna, and Misaka—and Rishu Proxy with a separately installed Perl runtime. These additions are not in the published release as of 2026-10-25. Full compatibility with every feature or ghost is not guaranteed. MiyoJS was verified with the actual engine and a minimal dictionary; Rishu with its official echo sample. Distributed MiyoPreview and Rishu ghosts remain unverified.

[User guide](https://furinlab.com/ourin/guide/) · [Published documentation](https://furinlab.com/ourin/docs/) · [Support and compatibility](https://furinlab.com/ourin/compatibility/)

ソース資料 / Source documentation: [追加7栞](docs/ADDITIONAL_SHIORI_ja-jp.md) / [Additional engines](docs/ADDITIONAL_SHIORI_en-us.md) · [SHIOLINK / MiyoJS](docs/SHIOLINK_ja-jp.md) ([English](docs/SHIOLINK_en-us.md)) · [里珠 Proxy](docs/RISHU_ja-jp.md) ([English](docs/RISHU_en-us.md)) · [日本語索引](docs/README_ja-jp.md) / [English index](docs/README_en-us.md)

## 全体構造

Ourinは、伺かのベースウェアとして次の層を分離して実装しています。

```text
Ghost / Shell / Balloon
          │
GhostManager ── GhostShioriRuntime ──┬─ YayaAdapter ── yaya_core
          │                           ├─ SatoriAdapter ── satori_core
          │                           ├─ ShiolinkAdapter ── external runtime
          │                           ├─ RishuProxyAdapter ── Perl
          │                           └─ Native SHIORI ── ShioriLoader / bundled engines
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

## 📖 詳細ドキュメント / Full documentation

この README は要約版です。詳細仕様・履歴・実験記録などの全文は [docs/README-full.md](docs/README-full.md) に移動しました。

- [全体構造](docs/README-full.md#全体構造)
- [📄 License / ライセンス](docs/README-full.md#-license--ライセンス)
- [🚀 開発環境のセットアップ / Development Setup](docs/README-full.md#-開発環境のセットアップ--development-setup)
- [📚 依存関係について / About Dependencies](docs/README-full.md#-依存関係について--about-dependencies)
- [🔌 外部 SSTP と Claude Code 連携 / External SSTP & Claude Code Integration](docs/README-full.md#-外部-sstp-と-claude-code-連携--external-sstp--claude-code-integration)
- [📖 ドキュメント / Documentation](docs/README-full.md#-ドキュメント--documentation)
- [🔒 セキュリティについて / Security](docs/README-full.md#-セキュリティについて--security)

---

**Sponsor:** If this project is useful to you, consider [sponsoring @eightman999](https://github.com/sponsors/eightman999).
