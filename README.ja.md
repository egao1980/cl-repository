# CL Repository

<img src="https://img.shields.io/badge/WARN-LLM%20GENERATED-FF6347"/>

Common Lisp のパッケージを OCI イメージとして配布し、プロジェクト用ツール `cl-repo` でインストール・lock・テスト・公開を行います。

言語版:
- English: `README.md`
- Russian: `README.ru.md`
- Japanese: `README.ja.md`

- **どの OCI registry も Lisp の registry になる。** パッケージは GHCR、Docker Hub、Quay、Harbor、自前の registry に置ける普通の OCI アーティファクトです。`oras`、`crane`、`skopeo` なら Lisp なしで pull できます。既定の registry は `ghcr.io/egao1980/cl-systems` です。
- **プロジェクトファイルは普通の `.asd`。** `cl-repo sync` は `:depends-on` にあるもの（`qlfile` があればそれも）をインストールします。パッケージ化のための追加情報は `.asd` の `:properties (:cl-repo …)` に書きます。
- **再現できるインストール。** `cl-repo.lock` は各パッケージのバージョン、digest、registry を固定します。最新の lock からの sync は解決をしません。
- **きれいなイメージでテスト。** `cl-repo test` は、プロジェクトのソースレジストリだけが見える新しい SBCL で `asdf:test-system` を実行します。
- **C コンパイラなしでネイティブライブラリ。** platform overlay には OS と arch ごとのビルド済み `.so` / `.dylib` / `.dll` と grovel 出力が入っています。
- **OCICL と互換。** cl-repo は OCICL のパッケージを読め、OCICL も cl-repo のパッケージを読めます。

## インストール

[Roswell](https://roswell.github.io/)（SBCL 付き）、[`oras`](https://oras.land/docs/installation)、python3 が必要です。

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash
```

クライアントは `~/.cl-repository-client`、コマンドは `~/.local/bin/cl-repo` に入ります。アップグレードは同じ行をもう一度実行します。新しいリリースは古いものの隣でビルド・確認され、失敗すれば古いものが残ります。`cl-repo --version` でインストール済みのリリースを表示します。

**保存イメージ。** Roswell の既定の Lisp が SBCL なら、`cl-repo` はプロセスごとにクライアントをロードせず、クライアントをロード済みの保存実行ファイルを起動します。macOS arm64 では `cl-repo --version` が 0.9 秒から約 0.2 秒になります。インストール時の確認がこれをビルドします。場所は `~/.cache/common-lisp/cl-repo/images/<client>/<lisp>/cl-repo` で、ルートは `CL_REPO_IMAGE_DIR` で変えられます。クライアントのディレクトリ、Lisp、OS、`CL_REPOSITORY_DEST` が変わったとき、またクライアントのソース（`src/`、`roswell/`、`*.asd`）がイメージより新しいときに作り直すので、編集した checkout は次の実行で新しいイメージになります。クライアントのツリーからパッケージが消えたときは、まずイメージを試験起動します。ビルドに失敗すると以前のようにクライアントをロードし、`<image>.failed` を記録します。1 時間後かクライアントのソースが変わったときに再びビルドを試みます。そのファイルを消せばすぐに試みます。`CL_REPO_IMAGE=0` で以前のようにクライアントをロードします。

**`ros install` の場合。** `ros install <client>/roswell/cl-repo.ros` はスクリプトのコピーを `~/.roswell/bin` に置きます。Windows では PowerShell と cmd.exe から使う `cl-repo.cmd` も置きます。Roswell はこのコピーをランチャーなしで実行するので、スクリプト自身がイメージを起動します。最初の実行が同じディレクトリに同じ規則で `cl-repo-ros`（`cl-repo-ros.exe`）をビルドし、以後の実行はそれを起動します。スクリプトの隣に置かれるファイルは、コピーがクライアントの `roswell/` から読みます。

**ほかのインストール方法。** クライアントは公開 OCI イメージなので、`install.sh` を使わずに `oras` で取ってこられます。普通の ASDF システムとして Lisp にロードすることもできます。SBCL 以外の Lisp でも動きます。[oras でクライアントを入れる](docs/reference.ja.md#oras-でクライアントを入れる)と[他の Lisp: CCL](docs/reference.ja.md#他の-lisp-ccl)を参照してください。

## はじめに

新しいプロジェクト:

```sh
cl-repo init my-lib                  # ./my-lib/: .asd、Rove テスト、CI と公開の workflow
cd my-lib && cl-repo test            # 作成直後から通る
cl-repo bundle                       # ネイティブライブラリ付きの実行ファイルを dist/<name>/ に（:entry-point が必要）
cl-repo bundle --target emscripten/wasm32 --miser <dir>   # web worker 用の Miser ワールドと VM
```

`--template protocol` はインメモリ backend 付きの CLOS プロトコル、`--template app` はコマンドラインプログラムを作ります。詳細: [docs/reference.ja.md](docs/reference.ja.md#新しいプロジェクト)。

`.asd` のあるディレクトリで:

```sh
cl-repo sync                         # 依存をインストールし cl-repo.lock を書く
cl-repo sync --target emscripten/wasm32 --export deps/   # 別のプラットフォーム向けに解決し、ソースをコピー
cl-repo test                         # sync してから新しいイメージで test-op を実行
cl-repo ros -e '(asdf:load-system "my-lib")' -q   # sync してからプロジェクト入りの Lisp を起動
cl-repo info alexandria              # registry にあるパッケージの情報
cl-repo install cffi:0.24.1          # 名前とバージョンでパッケージを依存関係ごとインストール
```

`.asd` が複数あるディレクトリではシステム名を指定します: `cl-repo test my-lib`。`cl-repo --help` で全コマンドを表示します。

## 基本の考え方

### registry と `latest` アンカー

バージョン `1.2.0` のパッケージ `foo` はイメージ `<registry>/<namespace>/foo:1.2.0` です。各システム名には、指しているリリースを示す小さなアンカー `foo:latest` もあります。名前だけの指定、`foo:latest`、依存の `"latest"` はどれもこのアンカーをたどります。`cl-repo info foo:latest` はアンカーを表示し、続けてそのリリースを表示します。解決は条件を満たす最新バージョンから始め、古いバージョンは競合があるときだけ調べます。

### `.asd` と `:cl-repo` メタデータ

`.asd` はデータとして読みます: `:version`、`:depends-on`、`:properties`。`#.` フォームは読み飛ばし、評価はしません。パッケージ化の追加情報（ネイティブライブラリ、overlay、CI 設定）は `:cl-repo` に書きます:

```lisp
(defsystem "my-lib"
  :version "1.0.0"
  :depends-on ("cffi")
  :properties (:cl-repo (:cffi-libraries ("libfoo")
                          :overlays ((:platform (:os "linux" :arch "amd64")
                                      :layers ((:role "native-library"
                                                :files (("lib/libfoo.so" . "libfoo.so"))))))))
  :components (...))
```

`cl-repo version` は `:version` を表示・設定し、`cl-repo version --bump patch` で上げます。完全な形式: [docs/spec.md](docs/spec.md#asdf-embedded-configuration)。

### lock ファイル

`cl-repo sync` は依存閉包を `cl-repo.lock` に記録します。lock が最新である間（プロジェクトの `.asd`、`qlfile`、`qlfile.lock`、`cl-repo.conf` の内容が変わっていない間）、sync は lock からインストールします。そうでなければ解決し直して lock を書き直します。`--locked` は lock が最新でないと失敗し、`--no-lock` は lock を使いません。`cl-repo restore` は lock の全エントリを入れ直します。プロジェクトがクライアント自身のツリーからロードするパッケージも `:client-tree t` 付きで lock されます。クライアントがそのパッケージの別バージョンを持つと、`--client-tree install` か `--client-tree accept` でどちらを使うか指定するまで sync は失敗します。詳細: [docs/reference.ja.md](docs/reference.ja.md#lock-ファイル)。

ネイティブライブラリや cffi-grovel ファイルを持つシステムは、自分自身の公開済みネイティブも受け取ります。`cl-repo sync` と `cl-repo test` は、checkout の `.asd` の `:version` と同じ公開バージョンの `native/` と `grovel-cache/` を checkout にコピーするので、クリーンなクローンが C ツールチェーンなしで動きます。checkout にないファイルだけを書き、`.cl-repo-own-overlay.sexp` に記録します。その公開コピーはシステムストアの隣の `own-overlay/systems/` にインストールされるので、ASDF の検索が checkout の代わりにそれを見つけることはありません。そのバージョンが公開されていなければ警告を出して続行します。`cl-repo run` と `cl-repo bundle` も同じように sync します。どれも `--no-own-overlay` で無効にできます。

### ストア

パッケージはバージョンごとに 1 回だけ `~/.local/share/cl-repository/systems/NAME/VERSION/`（`XDG_DATA_HOME` があれば `$XDG_DATA_HOME/cl-repository/systems/`）にインストールされ、全プロジェクトで共有されます。sync はインストール済みの各ツリーを、registry がそのタグで配布するイメージ（または lock が固定する digest）と比べ、古いものを取り直します。新しいツリーは `staging/` に展開してから差し替え、古いツリーは `replaced/` に移すので、動いている Lisp は開いたファイルを使い続けられます。コンパイル結果は `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/` に置かれます。

### エイリアスと提供元

1 つのパッケージが複数のシステムを提供できます（`cffi` は `cffi-toolchain`、`cffi-libffi` などを提供）。提供される名前ごとにリポジトリがあり、同じタグに同じイメージが入ります。名前だけの指定はそのパッケージ自身のリリースを選ぶので、別のパッケージがより高いタグにマウントしたエイリアスが選ばれることはありません。公開時、packager は別パッケージのイメージが入ったタグを上書きせず、その名前を警告付きで飛ばします。`CL_REPO_FORCE_ALIASES=1` でこれを無効にできますが、提供される名前自身のリリースは上書きしません。スラッシュ付きの名前（`foo/bar`）はパッケージ `foo` の中にあります。

### ネイティブ overlay

パッケージは OCI image index です。Lisp ソースの universal manifest が 1 つ、続いてプラットフォームごとにネイティブライブラリと grovel 出力の overlay manifest が並びます。`cl-repo sync` はマシンに合う overlay をすべて、汎用から具体の順に入れます。名前付き overlay（`cuda`）は指定したときだけ入ります: `cl-repo sync --overlay cuda`。grovel 出力は OS と arch にだけ依存するので、1 つの overlay がどの Lisp にも使えます。overlay はソースの公開後に追加できます。

## よくある作業

### 公開

```sh
cl-repo publish                      # ソースと、ファイルがそろった overlay をすべて
cl-repo add-overlay --os linux --arch amd64   # overlay を .asd に記録（ファイルを編集するだけ）
cl-repo publish --overlay            # このマシンに合う overlay
cl-repo publish --force              # 公開済みバージョンのソースと overlay を置き換える
```

ビルドしたライブラリは `lib/<key>/`、grovel 出力は `grovel/<key>/` に置きます。`cl-repo grovel` は sync してシステムをロードし、grovel overlay を書きます。既定以外の registry へは `--registry` / `--namespace` で同じように公開できます。詳細: [docs/reference.ja.md](docs/reference.ja.md#公開)。

### CI でテスト

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

この workflow は `cl-repo sync` と `cl-repo test` を実行します。`ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp` を自分のリポジトリにコピーしないでください。CI の追加設定は `.asd` に書きます。ソースのみの公開は `publish-source.yml`、ネイティブパッケージは `publish-native-package.yml` です。他の処理系、独自ジョブ、macOS の振り分け: [docs/ci.ja.md](docs/ci.ja.md)。

`cl-repo test --coverage`（SBCL 2.6+）はプロジェクト自身のコードの式、分岐、行のカバレッジを出します。`--coverage-min N` は N パーセント未満で失敗し、`--coverage-html` / `--coverage-lcov` はレポートを書きます。CI では `with: { coverage: "true" }`。詳細: [docs/reference.ja.md](docs/reference.ja.md#カバレッジ)。

Python の参照実装と比べるテスト（`uv run --with psutil …`）にはランナー上の uv が必要です: `with: { uv: "true" }`。 coursier で Maven アーティファクトを解決するテストには `with: { coursier: "true" }`（ネイティブの `cs`、JVM 不要）。 Maven を実行するテストには `with: { maven: "true" }`（Linux コンテナのように `mvn` がない環境では Temurin 21 と固定バージョンの Maven を導入）。

テスト用の環境変数（例: マトリクスの値ごとに 1 ジョブ）:

```yaml
jobs:
  versions:
    strategy:
      matrix:
        python: ["3.13", "3.14"]
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    with:
      os-json: '["ubuntu-latest"]'
      env: |
        MY_TEST_PYTHON=${{ matrix.python }}
```

### プライベートパッケージ

`cl-repo` は認証情報が見つからない限り匿名で pull します。順番は `CL_REPO_REGISTRY_TOKEN`、GitHub Actions の `GITHUB_TOKEN`、`docker login` の `config.json` です。`cl-repo publish` も同じ認証情報で push します。

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

詳細: [docs/reference.ja.md](docs/reference.ja.md#プライベートパッケージ)。

### ディスクの空きを作る

```sh
cl-repo prune                         # もう使われていないバージョンを表示
cl-repo prune --lock ../other-project # そのプロジェクトの lock にあるものも残す
cl-repo prune --delete                # 削除する（cl-repo gc も同じコマンド）
```

`prune` は各システムの最新と最後にインストールしたバージョン、lock と qlfile にあるもの、クライアント自身のシステムを残します。修復で `replaced/` に移されたツリーも表示します。

### 更新

- **依存:** lock にあるパッケージはそのバージョンのままです。`cl-repo.lock` を消して `cl-repo sync` を実行すると、全パッケージを公開済みの最新バージョンに解決します。
- **クライアント:** インストールの行をもう一度実行します。

## さらに読む

- [docs/reference.ja.md](docs/reference.ja.md): 全コマンドとオプション、環境変数、sync と lock の規則、`cl-repo test` と `cl-repo run`、ネットワークの振る舞い、OCICL、システム保護。
- [docs/ci.ja.md](docs/ci.ja.md): 用意された workflow と action、`ci-base` イメージ、他の処理系、self-hosted macOS。
- [docs/ci-native-publish.ja.md](docs/ci-native-publish.ja.md): マトリクスからネイティブ overlay をビルドして公開する。
- [docs/spec.ja.md](docs/spec.ja.md): OCI 形式、アンカー、lock の形式、`.asd` の設定。
- [docs/requirements/](docs/requirements/overview.ja.md): 要件とネイティブライブラリの規則。
- [docs/tutorial-local-testing-docker-act.ja.md](docs/tutorial-local-testing-docker-act.ja.md): Docker と `act` で workflow をローカル実行する。

### 例

| Example | Description |
|---------|-------------|
| [01-basic-usage](examples/01-basic-usage/) | REPL と CLI からシステムをロード |
| [02-publish-system](examples/02-publish-system/) | CL システムのビルドと公開 |
| [03-quicklisp-mirror](examples/03-quicklisp-mirror/) | Quicklisp を OCI にミラー |
| [04-native-deps](examples/04-native-deps/) | CFFI + platform overlays |
| [05-ci-workflow](examples/05-ci-workflow/) | GitHub Actions CI/CD |
| [06-asd-embedded-config](examples/06-asd-embedded-config/) | `.asd` 埋め込み OCI 設定 |
| [07-multiplatform-native-ci](examples/07-multiplatform-native-ci/) | 実 C ライブラリ + CFFI grovel + マルチプラットフォーム CI |
| [08-github-qlot-onboarding](examples/08-github-qlot-onboarding/) | GitHub / qlot プロジェクトを OCI へオンボード |

## このリポジトリのシステム

| System | Description |
|--------|-------------|
| `cl-oci` | OCI Image / Distribution 仕様を CLOS で表現するライブラリ |
| `cl-oci-client` | OCI Distribution Spec v1.1 HTTP クライアント |
| `cl-repository-packager` | CL システムを OCI アーティファクト化する ASDF プラグイン + build matrix |
| `cl-repository-client` | OCI registry からパッケージをインストールするクライアントライブラリ + CLI |
| `cl-repository-ql-exporter` | Quicklisp/Ultralisp から OCI へ一括エクスポート |

## 開発

[Roswell](https://github.com/roswell/roswell) と [qlot](https://github.com/fukamachi/qlot) が必要です。

```sh
qlot install
qlot exec ros run
```

または devcontainer（VS Code / Cursor + Roswell + Alive）を利用できます。

ユニットテスト:

```sh
qlot exec ros -e '(asdf:test-system "cl-oci")'
qlot exec ros -e '(asdf:test-system "cl-oci-client")'
qlot exec ros -e '(asdf:test-system "cl-repository-packager")'
qlot exec ros -e '(asdf:test-system "cl-repository-client")'
qlot exec ros -e '(asdf:test-system "cl-repository-ql-exporter")'
```

統合テスト（`localhost:5050` に Docker OCI registry が必要）:

```sh
docker run -d -p 5050:5000 --name oci-registry registry:2
qlot exec ros -e '(asdf:test-system "cl-repository-integration-tests")'
```

Docker + `act` を使った GitHub Actions ローカル検証:

```sh
act -W .github/workflows/test.yml -P ubuntu-latest=ghcr.io/catthehacker/ubuntu:act-latest
```

## ライセンス

MIT
