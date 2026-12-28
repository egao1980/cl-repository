# CL Repository OCI 仕様（日本語）

元ドキュメント: `docs/spec.md`

## 要点

- Common Lisp システムは **OCI Image Index** として配布します。
- 先頭 manifest は universal（`platform` なし）、続いて platform overlays を配置します。
- `artifactType`: `application/vnd.common-lisp.system.v1`
- config blob media type:
  `application/vnd.common-lisp.system.config.v1+json`
- layer は標準 OCI layer media type を使用します。
- OCICL 互換のため、source layer は `<name>-<version>/` プレフィックスを持ちます。

## 構成

1. Image Index（トップレベル）
2. Universal manifest（ソース）
3. Overlay manifests（OS/arch/implementation 依存物）

## アノテーション

- 標準 OCI: `org.opencontainers.image.*`
- CL 拡張: `dev.common-lisp.*`

## ネイティブ依存（cffi-libraries）

config blob の `cffi-libraries` は各ネイティブライブラリに `define-foreign-library`・`canary`・`search-path` を対応付けます。これらはパッケージのメタデータです。クライアントはインストール時にコードを実行しません。システム自身のローダーが ASDF ロード時に `search-path` を `cffi:*foreign-library-directories*` へ追加し、同梱ライブラリを絶対パスでロードします。`.asd` では名前文字列または `(name . plist)` を指定できます。

## `(:feature …)` 依存

ASDF の `(:feature EXPR DEP)` 依存は config blob の `depends-on` に条件を残す: `{"name": "pkg", "version": "ver", "feature": "(:or :win32 :windows)"}`（`version` は任意）。クライアントは、インストールする Lisp で式が成り立つとき（`uiop:featurep`）だけその依存を入れる。feature 式として読めない `feature` 文字列では依存は無条件のまま。古いクライアントは `feature` を無視してどこでも入れる（#406）。

## コンシューマ CI（`:ci`）

`.asd` の `:properties (:cl-repo (:ci …))` は canned GH Action（`ci` / `test-system.yml`）が読む CI 追加分です。`auto-package-spec` は無視します。リポジトリごとに `ci-install.lisp` をコピーしないでください。主システムの `test-op` が `:in-order-to` で指すシステム（`(test-op (load-op "foo/async/tests"))` や `(test-op (test-op "foo/test"))`）も、その依存とともに辿ります。

## スラッシュ名（`foo/bar`）

ASDF の二次システム（`ai-agent-protocol/mcp`）は GHCR のパス成分にできない。一次パッケージの tarball と `provides` 注釈に残す。クライアントは `foo/bar` → パッケージ `foo`（`oci-package-name`。`+` → `-plus-`、`setup-client.sh` と同じ）。独自 OCI リポジトリは `/` を含まない名前だけ（`cffi-toolchain`）。

## `skip-catalog` と `:latest`

`skip-catalog` は共有 `<ns>/catalog` だけを省略する（他リポの `GITHUB_TOKEN` は 403）。パッケージリポの `<ns>/<system>:latest` アンカーは常に書く（owning-repo トークンは書ける）。

## `cl-repo.lock`

S 式。エントリ（`:system`、`:version`、`:index-digest`、`:registry` など）のリストの後に 2 番目のフォーム `(:inputs (("name" "sha256:…") …))` が続く。プロジェクト直下の各 `.asd`、`qlfile`、`qlfile.lock`、`cl-repo.conf` の sha256（CRLF は LF として読む）である。これらの digest がファイルと一致する間だけ lock は最新である（閉包・ポリシー・系列・タグの検査も加わる）。ファイルの更新日時は使わない（#224）。古いクライアントは最初のフォームだけを読む。`:inputs` のない lock は他の検査が通れば最新で、sync（`--locked` でない）が記録を加える。

エントリの末尾に `:client-tree t` が付くことがある（#172）。プロジェクトはそのパッケージをインストールツリーでなくクライアント自身のツリー（`CL_REPOSITORY_DEST`）からロードする。バージョンはクライアントのもの、digest とレジストリは公開タグのもので、クライアントがそのパッケージを持たないマシンでは他のエントリと同じくインストールする。クライアントが別のバージョンを持つと sync は `client-tree-version-mismatch` を通知する。古いクライアントは普通のエントリとして読む。

## エイリアスのマウント

複数のシステムを提供するパッケージは、各提供名のリポジトリに同じタグでマウントされる。packager はマウントの前にそのタグの中身を読み、別パッケージのイメージが入っていればその名前を警告付きで飛ばし、`:latest` アンカーも変えない（#287）。`CL_REPO_FORCE_ALIASES=1` でもマウントするが、提供名自身のリリースは上書きしない。名前だけの指定（`latest`）では、パッケージ自身の最新リリースより上で別のイメージを持つタグは選ばない。

## ストア

`~/.local/share/cl-repository/`（`XDG_DATA_HOME` があれば `$XDG_DATA_HOME/cl-repository/`）の下に `systems/`、`staging/`、`replaced/` がある。各インストールは index digest を `.cl-repo-digest` に記録する。記録はこれだけで、以前の `systems/.digest-cache.sexp` はもう読み書きしない（#550）。古いツリーは `staging/` に展開した新しいツリーと 2 回の rename で差し替え、古いものは `replaced/NAME/VERSION-STAMP/` に移す。各レイヤーは `staging/` 内のファイルに pull し、そこでサイズと digest を確認し、レイヤーキャッシュ（`blobs/sha256/<hex>`、#638）に写して展開し、そのあと削除する。レイヤー全体をメモリに持つことはなく、中断したインストールが残したものは `cl-repo prune` が削除する（#526）。インストールのたびに、クライアントは新しいインストールのディレクトリだけを ASDF の source registry に加える。ストア全体を走査し直すのは、それができないとき（別のコードが registry を初期化し直したときなど）と、一連のインストールの最後に registry が古くなっているときだけ。`CL_REPO_FULL_RESCAN` に何か値を設定すると、0.27.74 より前と同じく、インストールのたびにストア全体を走査する。

## 注意

厳密な仕様（media types、anchors/referrers、layer roles、JSON 例）は `docs/spec.md` を参照してください。
