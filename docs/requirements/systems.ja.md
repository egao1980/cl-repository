# サブシステム要件（日本語）

元ドキュメント: `docs/requirements/systems.md`

## サブシステム

- `cl-oci`: OCI データモデル（descriptor/manifest/index/config/serialization）。SHA-256/SHA-512 ダイジェストは crypto-protocol の組み込み実装（ironclad 不要）。`cl-oci/asd-reader` が `.asd` を読む唯一の場所で、中のコードは評価しない
- `cl-oci-client`: OCI Distribution Spec HTTP クライアント
- `cl-repository-packager`: CL システムを OCI へパッケージング
- `cl-repository-client`: インストール/解決/CLI。init ファイルは使わない（パッケージが自身のネイティブライブラリをロードする）
- `cl-repository-ql-exporter`: Quicklisp/Ultralisp から OCI へエクスポート

## 設計方針

サブシステムは疎結合で再利用可能に保つ:
- transport と format を分離
- packaging と install/runtime を分離
- exporter はエコシステム移行用 bootstrap として扱う

各モジュールの詳細要件は英語版を参照してください。

（2026-08-14）`cl-oci-client` / `ql-exporter` の HTTP は `http-protocol` + `http-backend-dexador`（旧 dexador 直呼びを置換）。
