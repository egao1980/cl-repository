# cl-repo リファレンス

言語版: English (`reference.md`), Russian (`reference.ru.md`), Japanese (`reference.ja.md`)。

[README](../README.ja.md) は短い説明です。このページは `cl-repo` クライアントの詳細です: コマンド、オプション、環境変数、そして sync・lock・テスト・ネットワークの振る舞い。CI は [ci.ja.md](ci.ja.md)、パッケージ形式は [spec.md](spec.md) にあります。

- [なぜ cl-repo か](#なぜ-cl-repo-か)
- [クライアントのインストール](#クライアントのインストール)
- [oras でクライアントを入れる](#oras-でクライアントを入れる)
- [他の Lisp: CCL](#他の-lisp-ccl)
- [コマンド](#コマンド)
- [シェル補完](#シェル補完)
- [プロジェクト](#プロジェクト)
- [sync とストア](#sync-とストア)
- [lock ファイル](#lock-ファイル)
- [cl-repo test](#cl-repo-test)
- [Lisp の実行](#lisp-の実行)
- [バージョン](#バージョン)
- [公開](#公開)
- [古いバージョンの削除](#古いバージョンの削除)
- [プライベートパッケージ](#プライベートパッケージ)
- [ネットワーク](#ネットワーク)
- [OCICL パッケージの読み込み](#ocicl-パッケージの読み込み)
- [システム保護](#システム保護)
- [環境変数](#環境変数)

## なぜ cl-repo か

Quicklisp は Common Lisp ライブラリの導入には優れていますが、制約があります。月次更新の単一 curated snapshot 方式のため、同僚が 0.25 を使っている状況で `cffi` を 0.24.1 に固定するといった運用が難しく、再現可能ビルド用 lockfile もありません。さらに重要なのは、ネイティブ依存に対する標準的な仕組みがないことです。CFFI で C ライブラリをラップする場合、各利用者が groveler 実行のために適切な headers とコンパイラ toolchain をローカルに用意する必要があります。クリーンな CI マシンではこのセットアップコストがすぐに効いてきます。

`cl-repo` は別アプローチを取ります。各 CL システムを OCI アーティファクト（Docker イメージと同じフォーマット）としてパッケージ化します。任意の container registry（GHCR、Docker Hub、組織内 Harbor など）に push し、正確なバージョンタグで pull できます。すでにコンテナで使っている registry をそのまま Lisp package registry として使えるため、追加サーバー・追加アカウント・独自プロトコルは不要です。

最大の実利は **platform overlays** です。各パッケージは、特定の OS/arch（linux/amd64、darwin/arm64 など）向けに、事前ビルド済み `.so`/`.dylib`/`.dll` と pre-groveled CFFI 出力を含められます。これらは CI で一度だけビルドされ、ソースと一緒に配布されます。M1 Mac で `cl-repo install cffi` を実行すると、クライアントが適合 overlay を自動選択するため、インストール時に C コンパイラは不要です。CFFI grovel 出力は OS/アーキテクチャ依存で CL 実装依存ではないため、linux/amd64 の 1 つの overlay で SBCL、CCL、ECL を共通にカバーできます。pure-Lisp システムは overlay 不要で、universal source manifest だけでどこでも動作します。

qlot を使っている場合、`cl-repo` も「プロジェクト単位で依存を管理する」という思想は同じですが、輸送層を置き換えます。qlot が Quicklisp/Ultralisp の distribution から取得するのに対し、`cl-repo` は OCI registry から直接取得します。また [OCICL](https://github.com/ocicl/ocicl) と完全互換で、`cl-repo` パッケージは OCICL クライアントで使え、その逆も可能です。さらに標準 OCI アーティファクトなので、Lisp ツールなしでも `oras` / `crane` / `skopeo` で直接取得できます。

## 別のプラットフォーム向けのビルド

```sh
cl-repo sync my-app --target emscripten/wasm32 --export build/systems
```

`--target <os/arch>` はプロジェクトを別のプラットフォーム向けに解決する（[#657](https://github.com/egao1980/cl-repository/issues/657)）。`(:feature …)` 依存、`#+`、`#-` はターゲットの `*features*` に従い、overlay もターゲットのものが選ばれる。対象はターゲットだけで、このとき `--lisp` はそこで動く Lisp を指す。

| `--target` | Lisp |
| --- | --- |
| `emscripten/wasm32` | `miser` |
| `android/arm64`、`ios/arm64` | `ecl` |
| `linux/amd64`、`linux/arm64`、`darwin/amd64`、`darwin/arm64`、`windows/amd64` | `sbcl` |

それ以外のプラットフォームや、そこで cl-repo が知らない Lisp は `unknown-target` を通知する。クライアントやこのマシンの Lisp が持つものは、存在するとは数えない。パッケージは専用のストア `cl-repository/targets/<os>-<arch>-<lisp>/systems/` に入る。`cl-repo.lock` は `:lisps` の記録にターゲット（`"miser-emscripten-wasm32"`）を加え、他の Lisp のエントリを保つので、1 つの lock を両方に使える。

ビルドがロードするパッケージで、ターゲット用のネイティブがないものは拒否される（コンディション `target-natives-missing`、終了コード 1、リスタート `continue` は Lisp ソースだけで続行）。

- overlay はあるが、ターゲット用がない。
- ロードするシステムに、ターゲットの features で除外されない `:native-library` または grovel コンポーネントがあり、ターゲット用のビルド済みファイルがない。

そのような依存は `(:feature (:not :emscripten) "…")` で外すか、ターゲット用の overlay を公開する。テストシステムは検査しない。

`--export <dir>` はビルドがロードするソースを `<dir>/<package>/` にコピーする。テスト、Lisp に付属するシステム、プロジェクト自身は含まない。`--target` なしでも使える。`<dir>/closure.sexp` はパッケージをバージョン、digest、システムとともに列挙し、このマシンのパスを含まない。`<dir>` をソースレジストリの `(:tree …)` に入れて使う。次のエクスポートはディレクトリを置き換え、パッケージが同じならそのまま残す。他のものが入っているディレクトリは拒否される（`export-directory-in-use`）。

package-inferred-system がファイルから推論する依存は、今も cl-repo を動かす Lisp の features で読まれる。

## クライアントのインストール

`install.sh` はクライアントを `~/.cl-repository-client`、コマンドを `~/.local/bin/cl-repo` に入れる。もう一度実行するとアップグレードする。`~/.cl-repository-client` は `~/.cl-repository-client.releases/` の下のリリースディレクトリへのシンボリックリンク。アップグレードは新しいクライアントを新しいリリースディレクトリに作り、`cl-repo --version` で確かめてから、1 回の rename でシンボリックリンクをそこに向ける。各 `cl-repo` は起動時のリリースディレクトリから動くので、アップグレード中に動いているコマンドは自分のクライアントを使い続け、失敗したアップグレードは古いクライアントを残す。直前のリリースは残り、それより古いものは 1 時間変更がなければ削除される。アップグレードでは、インストール済みのクライアントが新しいクライアントのパッケージを取得する（`cl-repo client-deps <ディレクトリ> <名前…>`、0.55.0 以降）。1 回の解決、並列ダウンロード、レイヤーキャッシュにより、約 6 分が 1 分未満になる。初回のインストール、古いクライアント、`CL_REPOSITORY_PLATFORM` の指定時、失敗時は、これまでどおり `oras` で 1 つずつ取得する。

`install.sh` は `CL_REPOSITORY_DEST`（クライアントのディレクトリ、絶対パス）、`CL_REPO_BIN_DIR`（`cl-repo` を置く場所）、`CL_REPOSITORY_CLIENT_VERSION`（OCI タグ、既定は `latest`）、`CL_REPOSITORY_REF`（パイプで実行したときの `setup-client.sh` の git ref、既定は `main`）、`CL_REPOSITORY_PLATFORM`（`darwin/amd64` のような `os/arch`。入れるネイティブライブラリのプラットフォーム）を読む。既定のネイティブライブラリは、`cl-repo` を実行する Roswell の既定の Lisp 用のものである。書き出された `cl-repo` は、インストール先のディレクトリのクライアントを実行する。実行時に `CL_REPOSITORY_DEST` を設定すると別のディレクトリを使う（[#621](https://github.com/egao1980/cl-repository/issues/621)）。

クライアントのビルドは stdout に何も書かない。stdout はコマンドの出力だけで、アップグレード後の最初の実行（クライアントをコンパイルする）でも `V=$(cl-repo --version)` はバージョンの行を受け取る。コンパイラの出力は表示しない。`CL_REPO_VERBOSE=1` で stderr に出し、ビルドが失敗したときはエラーの前に stderr に出す。cl-repo 自身の警告と、ロード中のライブラリの警告はこれまでどおり stderr に出る。

`cl-repo` コマンドは CI の `sbcl-dynamic-space-mb` と同じ 4096 MB のヒープで SBCL を起動する（macOS の SBCL の既定は 1 GB で、大きなテストスイートのコールドコンパイルで使い切ることがある）。既定ではテスト用イメージも同じサイズになる。`CL_REPO_DYNAMIC_SPACE_MB=<MB>` で別のサイズを指定し、空または `0` なら Roswell と SBCL に任せる。

**クライアントを動かす Lisp（#630）。** `CL_REPO_HOST_LISP=<miser 実行ファイルの絶対パス>`、または `~/.config/cl-repository/host-lisp`（`$XDG_CONFIG_HOME`）にそのパスを 1 行で書くと、クライアント自体を [Miser](https://github.com/coalton-lang/miser) で動かす。環境変数が優先し、`roswell` または空なら Roswell の既定の Lisp を使う。プロジェクトは Roswell の既定の Lisp のままで、`cl-repo.lock`、オーバーレイ、テストイメージは変わらない。`load`、`grovel`、`bundle`、`test --coverage` と `CL_REPO_TEST_IN_PROCESS` 付きの `test` はクライアントにプロジェクトの Lisp が必要なため、Roswell の Lisp で動く。実行ファイルがない場合、Miser でない場合、Windows の場合は、その旨を表示して Roswell の Lisp を使う。

## oras でクライアントを入れる

クライアントは普通の OCI イメージなので、`install.sh` を使わずに `oras` で取ってこられる。バージョンを固定したいとき、好きなディレクトリに置きたいとき、自分の Lisp に読み込みたいときに使う。

**イメージ。** `ghcr.io/egao1980/cl-repository/cl-repository-client` は公開パッケージで、pull にログインは要らない。リリースごとにバージョン名のタグがある。`latest` はファイルを持たない小さなアンカーで、`org.opencontainers.image.version` アノテーションが最新のリリースを指す。リリースは image index で、全プラットフォーム共通のマニフェストが 1 つ、レイヤーが 1 つ（`cl-oci-<version>.tar.gz`）。レイヤーを展開すると `cl-oci-<version>/` になり、`cl-oci`、`cl-oci-client`、`cl-repository-client`、`cl-repository-packager`、`cl-repository-ql-exporter` の `.asd` とソース、`roswell/` のランチャー、クライアントの依存を並べた `qlfile` が入っている。依存（約 50 パッケージ）はイメージに入っていない。`ghcr.io/egao1980/cl-systems` の別パッケージである。

`client-dependencies.txt` には公開時の ASDF 依存パッケージのバージョンを記録します。複数のリリースが共存する場合、ランチャーとクライアントは記録されたバージョンを優先し、見つからなければ利用可能な最新版を選びます。この規則はクライアントツリー内だけで適用されます。

```sh
IMAGE=ghcr.io/egao1980/cl-repository/cl-repository-client
oras repo tags $IMAGE                                                  # すべてのリリースと latest
V=$(oras repo tags $IMAGE | grep -v '^latest$' | sort -V | tail -1)   # 最新のリリース（執筆時は 0.27.73）
```

**クライアントのソースだけ。** リリースのタグを `oras pull` するとレイヤーがファイルとして保存されるので、好きな場所に展開する。`latest` を pull しても何も保存されない。アンカーにはレイヤーがないからである。

```sh
oras pull $IMAGE:$V -o /tmp/cl-repo-pull
mkdir -p ~/cl-repo-src && tar -xzf /tmp/cl-repo-pull/cl-oci-$V.tar.gz -C ~/cl-repo-src
```

**依存も含めたクライアント。** `install.sh` と CI の action が実行する `setup-client.sh` が `oras` の pull を行う。クライアント、続いて `qlfile` の各パッケージとその依存を取り、ネイティブ overlay があるパッケージは、クライアントを読み込む Lisp 用のものも取る。スクリプトはその Lisp にプラットフォーム（`*features*`）を尋ねる。対象は Roswell の既定の Lisp か、`CL_REPOSITORY_LISP` が指す Lisp（`ccl-bin`）である。`CL_REPOSITORY_PLATFORM=os/arch` を指定すると尋ねずにそれを使う。そのプラットフォーム用の overlay がないパッケージはネイティブライブラリなしで入り、スクリプトがそれを表示する。その場合ライブラリはシステムのものを使う。bash、`oras`、python3 が必要。最初に `CL_REPOSITORY_DEST` を空にするので、専用のディレクトリを指定する。

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/.github/actions/setup-client/setup-client.sh -o setup-client.sh
CL_REPOSITORY_DEST=$HOME/cl-repo-client CL_REPOSITORY_CLIENT_VERSION=$V bash setup-client.sh
```

これで `~/cl-repo-client` に `cl-oci-$V/` と、依存ごとの `NAME-VERSION/` ディレクトリができる。同じスクリプトはクライアントのソースの `.github/actions/setup-client/` にもある。アップグレードは新しいバージョンでもう一度実行する。

**ビルド済みクライアント（CI）。** CI の action はこれらの pull を行わない。リリースのたびに `publish-client-bin.yml` が、プラットフォームごとにコンパイル済みのクライアントツリーを 1 レイヤーで公開する：`ghcr.io/egao1980/cl-repository/cl-repo-bin:<version>-<os>-<arch>`（不変）と `:latest-<os>-<arch>`、対象は `linux/amd64`、`linux/arm64`、`darwin/arm64`、`windows/amd64`。ツリーは `setup-client.sh` がそのプラットフォーム用に展開するものと同じで、加えて `_fasl/<implementation identifier>/` に SBCL の fasl が入る（Linux と Windows は Roswell の `sbcl-bin`、macOS は Homebrew の SBCL）。`setup-client` と `setup-lisp`（入力 `prebuilt`、既定 `auto`）はそれを digest 指定で `~/.cache/cl-repo-ci/client-bin/<digest>/` に pull し、`CL_REPOSITORY_DEST` をそこに設定する。self-hosted ランナーはこのディレクトリを保持し、hosted ランナーは `actions/cache` から復元する。`ci` action は `_fasl/` のあるツリーをそこへ対応付けるので、SBCL はコンパイルなしでクライアントを読み込む。別の Lisp や SBCL のバージョンは、自分の `_fasl/` サブディレクトリに一度だけコンパイルする。次の場合はソースツリーを pull する：そのクライアントのバージョンと Lisp のプラットフォームのタグがない（最初のビルド済みリリースより前のクライアント、Rosetta 上の `darwin/amd64` の CCL）、`prebuilt: "false"` を指定した、`CL_REPO_CLIENT_PREBUILT=false` を設定した、`pull-deps` が `"false"`。`latest` と固定した `CL_REPOSITORY_CLIENT_VERSION` は、どちらの経路でも同じバージョンに解決される。ビルド済みクライアントを使うと `CL_REPOSITORY_CLIENT_DIGEST` が設定される。

**コマンド。** クライアントに入っているランチャー `roswell/cl-repo` は、`install.sh` が書く `cl-repo` と同じように、Roswell の既定の Lisp で CLI を動かす。tar ファイルでは実行属性が付いていないので `sh` で実行する。

```sh
export CL_REPOSITORY_DEST=$HOME/cl-repo-client
sh $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo --version
sh $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo sync
```

**Lisp から使う。** ディレクトリを ASDF のソースレジストリに入れ、`cl-repository-client` をロードする。パッケージ名は `cl-repo`。`cl-repo` パッケージはクライアントをロードしてから存在するので、各フォームは別々のトップレベルフォームにしておく。

```lisp
(require "asdf")
(asdf:initialize-source-registry
 `(:source-registry (:tree ,(namestring (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")))
                    :ignore-inherited-configuration))
(asdf:load-system "cl-repository-client")
(cl-repo:ensure-default-registry)           ; ghcr.io / egao1980/cl-systems
(cl-repo:cmd-install "alexandria")          ; ストアに入れる（`cl-repo install alexandria` と同じ）
(cl-repo:configure-asdf-source-registry)    ; ASDF がストアを見るようになる
(asdf:load-system "alexandria")
```

プロジェクトでは `(cl-repo:cmd-sync :directory #p"/path/to/project/")` がそこでの `cl-repo sync` と同じことをする。依存を入れ、`cl-repo.lock` を書き、プロジェクトと依存をソースレジストリに入れるので、続けて `(asdf:load-system "my-project")` できる。パッケージは `install.sh` のときと同じストア（`$XDG_DATA_HOME/cl-repository/systems/`）に入る。

**新しいイメージ用にインストールする。** クライアントで一度の呼び出しから二つの値を受け取る。第 2 の値はデータとして子プロセスに渡す。たとえば `write` で書き出し、子プロセスで読み込む。

```lisp
(multiple-value-bind (names registry)
    (cl-repo:ensure-systems '("alexandria") :for-image :fresh)
  (format *error-output* "準備したシステム ~S~%" names)
  (write registry :readably t))
```

新しいイメージでは、システムを検索する前に受け取ったフォームで ASDF を初期化する。

```lisp
(require :asdf)
(asdf:initialize-source-registry registry)
(asdf:load-system "alexandria")
```

レジストリには現在のストアで選んだバージョンのディレクトリだけが入り、継承した設定は無視される。子プロセスからもこれらのパスにアクセスできる必要がある。クライアントは条件を満たすインストール済みのバージョンを再利用し、システムをロードせずに OCI の推移的依存関係を確認する。Lisp 処理系に付属するシステムは引き続き使える。必須パッケージがストアの外でしか見つからない場合、依存関係の解決はエラーになる。既定の `:for-image :current` では、呼び出し元から見えるシステムも使える。

## 他の Lisp: CCL

cl-repo の CI は SBCL のほかに CCL、ECL、ABCL もテストしている（[ci.ja.md](ci.ja.md#他の処理系)）。ここでは Roswell の Clozure CL（CCL、`ros install ccl-bin`）を使う。ECL や ABCL では Roswell での名前（`ecl`、`abcl-bin`）に置き換える。

**ABCL の JNA。** ABCL 上の CFFI には JNA が要る。`cl-repo` ランチャーとそれが起動する ABCL イメージは、`CLASSPATH` の jar を ABCL のクラスローダーに追加する（Roswell は `java -jar` で起動し、`CLASSPATH` は無視される）。そこに JNA がなければ `~/.cache/common-lisp/cl-repo/jna/` か `~/.m2` の `jna-5.14.0.jar` を使い、なければ Maven Central からそのキャッシュに取得して、固定した SHA-256 と照合する（[roswell/abcl-jna.lisp](../roswell/abcl-jna.lisp)）。

**クライアントは SBCL、プロジェクトは CCL。** いちばん簡単な方法。`cl-repo ros` は sync してから、指定した Lisp をプロジェクトのソースレジストリ付きで起動する。`-L ccl-bin` でその Lisp が CCL になる。

```sh
cl-repo ros -L ccl-bin -e '(asdf:load-system "my-project")' -q
```

**クライアントを CCL で動かす。** [oras](#oras-でクライアントを入れる) でクライアントを用意し、「Lisp から使う」のフォームで CCL にロードする。スクリプトではエラーで終了するようにしておく。CCL のデバッガは入力を待つので、端末のないスクリプトはそこで何時間も止まることがある。たとえば `sync.lisp`:

```lisp
(require "asdf")
(setf *debugger-hook*
      (lambda (condition hook)
        (declare (ignore hook))
        (format *error-output* "~&ERROR: ~a~%" condition)
        (uiop:quit 1)))
(asdf:initialize-source-registry
 `(:source-registry (:tree ,(namestring (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")))
                    :ignore-inherited-configuration))
(asdf:load-system "cl-repository-client")
(cl-repo:cmd-sync :directory (uiop:getcwd))
(asdf:load-system "my-project")
(uiop:quit 0)
```

```sh
cd my-project
CL_REPOSITORY_DEST=$HOME/cl-repo-client ros -L ccl-bin +Q -l sync.lisp -q </dev/null
```

CLI そのものも CCL で動く: `ros -L ccl-bin +Q -- $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo.ros sync`。ランチャー `roswell/cl-repo` と `install.sh` が書く `cl-repo` は常に Roswell の既定の Lisp を使う。`ros use ccl-bin` で、すべての `ros` コマンドの既定が CCL になる。0.27.76 から、CCL でエラーがデバッガに届くと `cl-repo.ros` は 1 で終了する。それまでは CCL のブレークループが閉じた stdin から EOF を読み、コマンドは 0 で終了していた（[#310](https://github.com/egao1980/cl-repository/issues/310)）。

最初のロードではクライアントと依存を CCL でコンパイルするので数分かかる。ネイティブライブラリが読み込めないとき、クライアントは非同期 HTTP バックエンドが使えないと警告し、代わりに dexador を使う。

**Apple Silicon、CCL 1.14。** CCL 1.14（2026-10-28）は、ネイティブの darwin-arm64 と linux-arm64 ビルドを含む最初のリリースである。Roswell の `ccl-bin` がそれを入れるのは、次の Roswell リリースまでは Roswell HEAD（[roswell#625](https://github.com/roswell/roswell/pull/625)、26.10.119 より後）だけである。Roswell 26.10.119 以前は x86_64 ビルドを入れ、その `ros` は arm64 ビルドを起動できない（"ccl-bin/1.14 does not exist"）。`setup-client.sh` はこの CCL にプラットフォームを尋ね、darwin/arm64 の overlay を取得する。

```sh
brew install --HEAD roswell          # or build Roswell from git
ros install ccl-bin/1.14             # 既定の Lisp にもなる（下記）
ros -L ccl-bin/1.14 -e '(princ (lisp-implementation-version))' -q
# Version 1.14 (v1.14) darwinarm64
CL_REPOSITORY_DEST=$HOME/cl-repo-client-ccl CL_REPOSITORY_CLIENT_VERSION=$V CL_REPOSITORY_LISP=ccl-bin/1.14 bash setup-client.sh
# Native overlays for darwin/arm64 (from the Lisp (ros -L ccl-bin/1.14))
```

`ros install` は入れた Lisp を Roswell の既定にもするので、`cl-repo` コマンドと素の `ros` はすべて CCL 1.14 を起動するようになる。`ros use sbcl-bin` で既定が SBCL に戻る。Roswell は既定を `~/.roswell/config` に保存し、同じユーザーで動く CI ランナーを含め、そのマシンのすべての Roswell がそれを読む。

**CCL 1.14 arm64 でのバックエンド。** CCL 1.14 arm64 は http-backend-async 0.2.37 以降で非同期バックエンドを使う。arm64 の OpenSSL（cl-stack-ssl）と libuv（event-backend-libuv）の overlay は読み込め、`ensure-http-backend` は非同期バックエンドを返し、CCL 1.14 で HTTPS 経由の `cl-repo install cl-stack-zstd` と、それを使うプロジェクトの `cl-repo test` は通る。それより古い http-backend-async はコンパイルできない。CCL 1.14 の arm64 コンパイラは 30 個以上の値を閉じ込めるクロージャで失敗する（"vinsn immediate 260 (shift 0) out of range for operand class :SIMM9"、[http-backend-async#101](https://github.com/egao1980/http-backend-async/issues/101)。CCL は 1.14 の後でこれを修正し、0.2.37 にはそのようなクロージャがない）。古い http-backend-async では、0.27.76 からクライアントは非同期バックエンドが使えないと警告して dexador を使う（[#309](https://github.com/egao1980/cl-repository/issues/309)）。0.27.75 ではこのエラーでリクエストを送るすべてのコマンドが止まるので、`CL_REPO_HTTP_BACKEND=dexador` を設定する。

**Apple Silicon、古い CCL（Rosetta）。** Roswell の 1.14 より前の `ccl-bin`、および Roswell 26.10.119 以前の `ccl-bin` は Rosetta で動く x86_64 ビルドで、x86_64 のネイティブライブラリが必要である。0.27.75 より前の `setup-client.sh` は `uname -m`（arm64）でそれを選んだため、CCL はクライアントを読み込めなかった（`incompatible architecture`、[#301](https://github.com/egao1980/cl-repository/issues/301)）。0.27.75 で修正済み：スクリプトは Lisp に尋ねるので、CCL を指定してそのまま実行する。

```sh
CL_REPOSITORY_DEST=$HOME/cl-repo-client-ccl CL_REPOSITORY_CLIENT_VERSION=$V CL_REPOSITORY_LISP=ccl-bin bash setup-client.sh
```

OpenSSL と libuv のパッケージにはまだ darwin/amd64 の overlay がないので、この CCL と Intel Mac の CCL はシステムの OpenSSL と dexador バックエンドを使う。

## コマンド

```sh
cl-repo init my-lib --template library
cl-repo bundle [system]
cl-repo sync [system]
cl-repo test [system]
cl-repo run -- sbcl --script tool.lisp
cl-repo ros --system foo/tool -l tool.lisp -q
cl-repo grovel [system]
cl-repo publish
cl-repo add-overlay
cl-repo publish --overlay
cl-repo version --bump patch
cl-repo install alexandria
cl-repo info cffi:latest
cl-repo prune
cl-repo completion bash
```

`cl-repo --help` で全コマンドとオプションを表示する。上にないもの: `load <names…>`（必要ならインストールしてロード）、`update`（インストール済みの全システム）、`list`（`--remote` で registry に問い合わせ）、`search <query>`、`lock`（プロジェクト内では sync してから依存関係の閉包で `cl-repo.lock` を書く。プロジェクト外ではインストール済みの全システムの lock）、`restore`（最新かどうかに関係なく `cl-repo.lock` の全エントリを入れる）、`verify [name]`（インストール済みのシステムをファイルマニフェストと照合）、`config init` と `config show`（`cl-repo.conf`）。`--registry <url>` と `--namespace <ns>` で別の registry を選ぶ（既定は `https://ghcr.io` / `egao1980/cl-systems`）。`cl-repo --help` には `--quiet`、`--dry-run`、`load` のソースポリシー用オプション（`--with`、`--deny`、`--source` など）もある。システムをロードできないとき `load` は 0 以外で終了する。ソース `ql` には Quicklisp をロード済みの Lisp が必要で、コマンドラインにはないためエラーでそう伝える。

コマンドにないオプション、値のないオプション、余分な引数があると、コマンドは何もせずに終了コード 2 で止まり、一番近いオプションを示す（0.49.0 より前は黙って無視していた、[#618](https://github.com/egao1980/cl-repository/issues/618)）。オプションと値は 2 つの引数である。zsh では、`--lisp ccl-bin` を持つ引用符なしの `$X` は 1 つの引数になる。`info` は名前がレジストリにないときも 2 で終わる。どちらかはメッセージで分かる。

`sync`、`test`、`grovel` はシステムを位置引数か `--system NAME` で受け取る。`.asd` が複数あるディレクトリで `cl-repo test cl-oci-client` を実行すると、そのシステムだけを sync してテストする。

`install` は名前、`name:version`、完全な参照を受け取る。`name:latest`（大文字小文字を問わない `latest`、Lisp からは `:latest`）は、名前だけの指定と同じく、システム名アンカーをたどってそれが指すリリースを選ぶ。`info` はリリースの image index を表示する。システム名アンカー（`cl-repo info cffi-toolchain:latest`）では、アンカーのシステム名、`alias-for`、バージョンを表示し、続けてそのリリースを表示する。 `install` はインストールしたものの依存関係の閉包（`:depends-on`、テストは含まない）も入れ、何もロードしない。`--no-deps` は指定したパッケージだけを入れる（0.33.0 より前はこれが既定、#413）。`load` は同じものを入れてから、クライアント自身のプロセスにシステムをロードする。

## シェル補完

お使いのシェル用のスクリプトを生成します。Bash では `~/.bashrc`、Zsh では `~/.zshrc` に、保存したファイルを読み込む `source` 行を追加します。Zsh では読み込む前に `autoload -Uz compinit && compinit` を実行します。Fish はファイルを自動で読み込みます。PowerShell ではドットで始まる行を `$PROFILE` に追加します。

```bash
cl-repo completion bash > ~/.cl-repo.bash
source ~/.cl-repo.bash
```

```zsh
cl-repo completion zsh > ~/.cl-repo.zsh
source ~/.cl-repo.zsh
```

```fish
mkdir -p "$__fish_config_dir/completions"
cl-repo completion fish > "$__fish_config_dir/completions/cl-repo.fish"
```

```powershell
cl-repo completion powershell > "$HOME/cl-repo.ps1"
. "$HOME/cl-repo.ps1"
```

スクリプトには、生成時にインストールされているシステムの名前が `install`、`info`、`load` の補完候補として含まれます。生成時に参照するのはローカルの名前だけです。先頭が `-` の名前や、ASCII 英数字と `._+-/` 以外の文字を含む名前は除外されます。システムのインストール後やクライアントの更新後は、生成コマンドを再実行して新しいシェルを開いてください。

Lisp で `(cl-repo:completion-script :bash :systems nil)` を呼び出すと、システム名を含まないスクリプトが返ります。補完候補を指定するには文字列のリストを渡します。`:systems` を省略するとローカルの一覧を使います。

## 新しいプロジェクト

```sh
cl-repo init my-lib                       # ./my-lib/
cl-repo init kv-protocol --template protocol
cl-repo init hello --template app --author "Ada" --description "Says hello"
cl-repo init                              # ここに。ディレクトリ名がプロジェクト名
```

`init` は first-party の形でプロジェクトを書き、作成直後から `cl-repo test` が通ります:

- `<name>.asd`: `:version "0.1.0"`、`:author`、`:license`、`:description`、`:depends-on`、Rove の `<name>/tests` と `test-op` のリンク。`:sources` はなし（`:oci` が既定）、overlay が必要になるまで `:cl-repo` プロパティもなし（`cl-repo add-overlay`）。
- `src/`、`tests/`（Rove）、`README.md`、`LICENSE`（MIT）、`.gitignore`（`cl-repo.lock`、`.cl-repository/`、fasl）、`.gitattributes`（`.lisp` / `.asd` / `.ros` は LF）。
- `.github/workflows/test.yml`（`test-system.yml`: Linux、macOS、Windows）と `publish-checkout.yml`（`publish-source.yml`、手動実行）。

テンプレート:

| `--template` | 書くもの |
|--------------|----------|
| `library`（既定） | 関数一つとそのテストを持つパッケージ |
| `protocol` | 総称関数、`use-value` リスタート付きの基底コンディション、インメモリの参照 backend。`kv-protocol` ならコンディションは `kv-error`、`kv-not-found` |
| `app` | `cli-protocol` + `cli-backend-clingon` のコマンドライン、`:entry-point "<name>:main"` |

オプション: `--dir <path>`（`./<name>/` の代わりにそこへ書く）、`--author`（既定: `git config user.name`）、`--description`、`--license`（既定 `MIT`。`LICENSE` ファイルは MIT のときだけ）。

名前は ASDF のシステム名: 小文字、数字、`. _ + -`。既存のディレクトリ（新しい clone）では `README.md` と `LICENSE` はそのまま、`.gitignore` / `.gitattributes` には足りない行が追加されます。テンプレートが書くほかのファイルがすでにあると、`init` はそれを列挙して何も書きません（コンディション `project-file-exists`、`init-error` の一種）。

## プロジェクト

普通の `.asd` で足ります。同じディレクトリの `qlfile` / `qlfile.lock` も、各エントリの依存関係とともに入ります。`qlfile` だけのディレクトリもプロジェクトです。registry にない `:depends-on` や qlfile の名前は公開してからインストールするので、まだ registry にないプロジェクトにも Quicklisp の dist は要りません。

cl-repo は `.asd` をデータとして読みます。`#.` フォームは読み飛ばして評価しないので、`#.` でパッケージや値を作る `.asd` からも `:version` と `:depends-on` が取れます。

既定のレジストリは `https://ghcr.io` / `egao1980/cl-systems` です。source-registry の設定ファイル（`~/.config/common-lisp/source-registry.conf.d`）は読みません。渡された `CL_SOURCE_REGISTRY` の `:tree` / `:directory` は、プロジェクトの後ろに置いて sync・test・run で同じく使います。

cl-repo が起動するイメージ（クライアント、テストイメージ、`cl-repo run` の Lisp）はすべて 1 つの fasl ルート `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/` にコンパイルする。SBCL では、そこでのコンパイルは fasl ごとの排他ロック（fasl の隣の `<fasl>.lock`）を、ロードは共有ロックを持つので、並行実行が互いの fasl をロード中に消すことはない。 `<impl>` は UIOP の implementation identifier。ECL ではその後にビルドのライブラリディレクトリの短いハッシュが付く（`ecl-26.5.5-unknown-macosx-arm64-3fb08e56`）。ECL の fasl は特定の libecl にリンクされるので、同じバージョンの 2 つの ECL ビルド（Homebrew、Roswell）は fasl を共有してはいけない（#408）。

## sync とストア

解決は各パッケージの条件を満たす最新バージョンから始め、古いバージョンは競合が起きたパッケージについてだけ取得します。lock にないパッケージは、インストール済みの最新版ではなく公開済みの最新版に解決します。インストール済みのコピーでも、クライアント自身のツリー（`~/.cl-repository-client`）にあるコピーでも、古ければ更新されます。最新版はプロジェクトが最初に探すインストールツリーに入り、lock にも記録されます。lock にあるパッケージはそのバージョンのままで、どのレジストリにも問い合わせられないときはインストール済みのバージョンを使います。公開済みのバージョンがすべて `(:version name min)` より古いときは `cl-repo: agent-tools 0.4.1 or later is required; the registry has 0.4.0 (published versions: 0.3.2, 0.4.0)`（コンディション `unsatisfied-dependencies`）で失敗し、古いバージョンのものは何もインストールしません。

名前だけの指定はそのパッケージ自身のリリースを意味します。リポジトリの新しいタグに別パッケージのイメージが入っている場合（マウントされたエイリアス: `blackboard-protocol:0.3.0` には `capability-protocol` 0.3.0 が入っていて、これも `blackboard-protocol.asd` を含む）、そのパッケージ自身の最新リリースより上で別のイメージを持つタグは選びません。そのリリースはパッケージ自身のアンカーから、なければパッケージ自身のイメージを持つ最新のタグから決まります。アンカーが別のパッケージを指している場合（`cl-oci-client:latest` は `cl-oci` を指す）は、新しいタグも選択肢に残ります。

`cl-repo install` と `sync` はバージョンごとに `~/.local/share/cl-repository/systems/NAME/VERSION/`（`XDG_DATA_HOME` が設定されていれば `$XDG_DATA_HOME/cl-repository/systems/`）を作ります。各インストールディレクトリは取得元の index digest を記録します。sync はクロージャ内のインストール済みツリーを、そこにあるべきイメージと比べます。古い `cl-repo.lock` がそのバージョンに固定する digest、なければレジストリがそのタグで配布する digest です。別の digest を記録したツリーや記録のないツリーは取り直します。新しいツリーは `systems/` の隣の `staging/`（ASDF のツリーの外）に展開し、2 回の rename で差し替えます。古いツリーは `replaced/NAME/VERSION-STAMP/` に移ります。古いツリーをロードした Lisp は、開いたファイルとライブラリを使い続けられます。sync はこの確認を依存の走査の前に行うので、古いイメージが含んでいたシステムは「ない」とみなされます。走査の後にももう一度行います。

sync はストアを走査しない。ストア内のシステムは、インストール済みの各バージョンが持つ `.asd` ファイルの一覧（`.cl-source-registry.cache`、なければファイルマニフェスト）から読む。走査するのは、どちらも無いバージョンのディレクトリと、インストール後に手で変更されたものだけ。プロジェクトの Lisp も同じ一覧（`~/.cache/common-lisp/cl-repo/registry/` に置く）から起動する。インストール済みバージョンやクライアント自身のツリーの*サブフォルダ*に手で追加した `.asd` は一覧に無いので、`CL_REPO_FULL_RESCAN=1` で全体を走査する（[#638](https://github.com/egao1980/cl-repository/issues/638)）。

## lock ファイル

`cl-repo sync`（したがって `test` と `run` も）はプロジェクトの依存閉包を `cl-repo.lock` に記録する。各パッケージのバージョン、index digest、レジストリで、プロジェクトのレジストリがその後ロードするバージョンそのもの。lock が最新である間（プロジェクト直下の `.asd`、`qlfile`、`qlfile.lock`、`cl-repo.conf` の内容が lock を書いたときと同じで、依存の走査が届くものをすべて lock している）、sync は lock からインストールする。解決もタグ一覧の取得もせず、ローカルにないバージョンだけを digest を確かめてから取得する。そうでなければ解決して lock を書き直す。`--locked` は lock が最新でないとき解決せずに失敗する。`--no-lock` は lock を読まず書かずに解決する。`cl-repo restore` は lock の全エントリを入れ直す。

テスト対象システム自身のネイティブ (#506): トップレベルの `<system>.asd` が `:native-library`、`grovel-file`、`cffi-grovel`、ロール `"native-library"` のオーバーレイレイヤーのいずれかに触れていると、sync、test、run、bundle（既定で有効、`--no-own-overlay` で無効）は、ソースポリシーが許すレジストリから対象プラットフォーム向けの公開済み `<system>:<.asd の :version>` そのものをインストールし、その `native/` と `grovel-cache/` のファイルを checkout にコピーする。このインストールは `cl-repo.lock` に入らない。checkout にある既存ファイルは上書きしない。書いたものは `.cl-repo-own-overlay.sexp` に `(:from "<インストール先>" :files (...))` として記録する。checkout 自身がビルドしたものが優先される (#595)。`lib/<os>-<arch>/` にファイルがあれば `native/` はコピーせず、`grovel.lisp` が公開版と異なれば `grovel-cache/grovel.cffi.lisp` はコピーしない。以前に書いたコピーは、公開ファイルのままであれば削除する。そのバージョンが公開されていなければ警告 `own-overlay-unavailable` を出して続行する。到達できないレジストリは報告して飛ばす。`cl-repo grovel` はコピーしない。

ファイルの更新日時は使わない（新しい checkout ではすべてのファイルの日時が変わる）。lock はこれらの各ファイルの sha256（CRLF は LF として読む）をエントリの後の 2 番目のフォーム `(:inputs (("name" "sha256:…") …))` に記録する。古いクライアントは最初のフォームだけを読むので、この lock も読める。この記録のない lock（古いクライアントが書いたもの）は他の検査が通れば最新とみなし、そこからインストールする sync がエントリを変えずに記録を加える。`--locked` はファイルを変えない。

レジストリも digest も持たないエントリ（ローカルだけのインストール）がインストールされていなければ lock は最新でなく、`--locked` はそこで失敗する。バージョンがタグでないエントリ（`:version` のないパッケージは `latest` としてインストールされる）は digest で取得する。

パッケージの系列が混ざった lock も最新ではない。古いマルチシステムのイメージ（`sql-backend-postgres:0.1.0` は `sql-protocol.asd` 0.1.0 を含む）が、それが含むシステム自身の新しいパッケージ（`sql-protocol` 0.2.0）と並ぶ場合である。sync はまず、そのイメージのツリーが古ければ取り直し、次に公開済みの最新バージョンへ解決し直し、それでも混ざるなら失敗する（condition `mixed-package-lines`）。同じファイルの 2 つのインストールは系列を混ぜない。システム自身のインストールのファイルがすべてバイト単位で同じまま別のインストールにあれば、別のインストールはそれを含む束とみなす（1 つの checkout を共有する import、`woo` が含む `clack-handler-woo`）。

`latest` は動くタグである。lock が記録したのと別の digest を指すとき、レジストリがまだ提供していれば lock の digest を取得し、提供していなければ lock は最新でなく sync は解決する（`--locked` は失敗する）。リリースタグが別の digest を指すときは従来どおり失敗する（`lockfile-digest-mismatch`）。

### クライアント自身のツリーのパッケージ

クライアントは自分の依存（alexandria、babel、http-protocol など）を `~/.cl-repository-client`（`CL_REPOSITORY_DEST`）に置き、プロジェクトのレジストリはインストールツリーの後にこのツリーを探す。プロジェクトがそこからロードするパッケージも lock される。バージョンはクライアントのもので、`:client-tree t` と、そのタグが指す digest が付く。インストールツリーにはコピーしない（[#172](https://github.com/egao1980/cl-repository/issues/172)）。sync のたびに、これらのエントリを動いているクライアントと照らし合わせる。

- クライアントが lock のバージョンを持つ: そのまま使う。
- クライアントがそのパッケージを持たない: 他のエントリと同じくインストールする。
- クライアントが別のバージョンを持つ（クライアントを更新した、または別のクライアントのマシンで lock を書いた）: sync は `cl-repo.lock locks alexandria 1.0.1, but the client's own tree has alexandria 1.0.2, …`（コンディション `client-tree-version-mismatch`）で失敗する。プロジェクトが lock と違うバージョンで動くことはない。`--client-tree install` は lock のバージョンを、プロジェクトが最初に探すインストールツリーに入れる。`--client-tree accept` はクライアントのコピーを使い、lock に書く（`--locked` でも）。`CL_REPO_CLIENT_TREE=install|accept` も同じ。Lisp ではリスタート `install-locked-version` と `use-client-version`。`*client-tree-accept-writes-lock*` が NIL なら `use-client-version` は lock を書き換えない。解決し直す sync も古い lock と同じように照らし合わせる。

デフォルトは `error`。CI では `ci` アクションと用意された workflow のデフォルトが `accept` で、lock は書かれない。ジョブはランナーのクライアントを使い、コミット済みの `cl-repo.lock` はそのまま（[#375](https://github.com/egao1980/cl-repository/issues/375)、[CI](ci.ja.md#クライアントツリーの-lock-エントリ)）。解決し直す sync（lock が最新でない）は、他の解決する sync と同じく checkout に新しい lock を書く。

プロジェクトまたはその依存が `:version` で求める下限に届かないクライアントのリリースは使わない。その場合 `accept` は `cl-repo.lock` のバージョンをインストールする。それも古すぎれば、sync は解決し直す。どちらもできなければ、エラーがその下限を示す（[#620](https://github.com/egao1980/cl-repository/issues/620)）。

lock のバージョンがこの下限に届かず、クライアントのリリースが満たす場合、その lock は古い。sync は `--client-tree install` でも何もインストールせずに止まり、該当するパッケージをすべて、lock のバージョン、クライアントのバージョン、必要なバージョンとともに示す（コンディション `locked-releases-below-floor`）。lock を更新するには同じコマンドを `--client-tree accept` 付きで実行する（クライアントのバージョンを使い、`cl-repo.lock` を更新する）か、`cl-repo.lock` を削除して `cl-repo sync`（すべてのパッケージを解決し直す）を実行する。いずれにせよ解決し直す sync は古いバージョンを使わない（[#624](https://github.com/egao1980/cl-repository/issues/624)）。

古いクライアントが書いた lock にはこのエントリがない。lock は最新のままで、`--locked` でない sync がエントリを加える。

プロジェクトがクライアントのツリーからロードするパッケージの依存を、プロジェクトはインストールツリーから、クライアントは自分のコピー（より新しいもの、または lock が固定したもの）からロードする場合、そのパッケージもクライアントのバージョンでインストールツリーに入れる。プロジェクトのイメージとクライアントは fasl のルートを共有するので、そうしないとプロジェクトがクライアントのコピーを別の依存に対してコンパイルし直してしまう（[#182](https://github.com/egao1980/cl-repository/issues/182)）。

プロジェクトが実行中のクライアント自体をロードする場合（cl-stack の `pins-test` は `cl-oci-client` に依存する）、プロジェクトがインストールツリーから lock のバージョンでロードする他のパッケージのうち、クライアントのツリーにそのバージョンがないものも不一致として扱う。`encoding-protocol` 0.12.0 を固定した古い lock と 0.19.0 でビルドされたクライアントの組み合わせは、イメージの起動前に同じように失敗する。`accept` はこの実行ではクライアントのリリースを使い、それをクライアントツリーのエントリとして lock に書く（[#564](https://github.com/egao1980/cl-repository/issues/564)）。

## cl-repo test

テスト用に新しく起動する SBCL のヒープサイズは、対象システムの `.asd` の `defsystem` に `:properties (:cl-repo (:test (:dynamic-space-size "12GB")))` を追加して指定できる。正の整数の直後に `MB` または `GB` を付ける（大文字と小文字は区別せず、1 GB は 1024 MB）。Roswell で別の SBCL を選んだ場合も、継承したサイズや `CL_REPO_DYNAMIC_SPACE_MB` よりこの指定が優先される。クライアント自身、同一プロセス内のテスト、他の Lisp には影響しない。

`cl-repo test` は同じ SBCL の新しいイメージでテストを実行し、そこにはソースレジストリだけを渡す。クライアント自身のシステム（dexador、cl+ssl とその OpenSSL）はロードされない。`CL_REPO_TEST_IN_PROCESS=1` でクライアントのイメージ内で実行する。そこでは、プロジェクトの依存のコンパイルはコンパイラの note、style-warning、`; compiling file` の行を出さない。依存の本当の warning は出し、プロジェクト自身のファイルはすべて出す。`CL_REPO_VERBOSE=1` で依存の note も出す。

`CL_REPOSITORY_LISP`（または `cl-repo test --lisp <name>`）は、CI と同じく、テストを実行する Roswell の Lisp を指定する：`CL_REPOSITORY_LISP=ecl/26.5.5 cl-repo test`。クライアントが動いている Lisp と違う場合、テストイメージは `ros -L <name> +Q` で起動し、sync はクライアントで行う。コマンドはテストの前に Lisp を表示し（`; cl-repo: testing <system> in a fresh image (ros -L ecl/26.5.5)`）、イメージも自分の名前を出す（`; cl-repo: test image: ECL 26.5.5`）。クライアントのイメージで実行するテスト（`CL_REPO_TEST_IN_PROCESS=1`）は Lisp を切り替えられず、「cannot test on <name>」（コンディション `test-lisp-unavailable`、リスタート `continue` でここで実行）で失敗する。SBCL 以外の Lisp でのカバレッジは `coverage-unsupported` で失敗する。

`(:feature …)` 依存もその Lisp に従う（#469）。`cl-repo sync --lisp <name>`、`cl-repo test --lisp <name>`、`cl-repo install <ref> --lisp <name>`、`CL_REPOSITORY_LISP`、`cl-repo run -- ros -L <name> …` は、EXPR がその Lisp かクライアントが動く Lisp で成り立つとき `(:feature EXPR DEP)` を解決する。クライアントはその Lisp に `*features*` と同梱システムを一度だけ尋ね（`ros -L <name> +Q`）、バージョン付きの名前なら答えを `$XDG_CACHE_HOME/cl-repository/lisp-features/` に保存する。尋ねられないときは `lisp-features-unavailable`（リスタート `use-running-lisp`）。このとき `cl-repo.lock` は和集合を持つ：inputs の後に `(:lisps (("sbcl" :features … :systems ()) ("ecl" :features … :systems ("sockets" …))))` の記録、一部の Lisp だけが必要とするエントリには `:lisps ("ecl")`。lock からの sync は自分の Lisp のエントリだけを入れ、解決する sync は lock にある Lisp を保つ。記録のない lock はクライアントの Lisp 用に解決されたものとみなす：別の Lisp の `--lisp` では最新でなく（「it was resolved for sbcl, not ecl」）、`--locked` なしの sync が書き直す。ターゲット Lisp に同梱のシステム（Miser の `miser-ffi`、ECL の `sockets`）は、SBCL の `sb-*` contrib と同じくその Lisp では存在するとみなし、レジストリで探さず lock にも書かない。クライアントの Lisp だけの sync は従来どおり lock を書く。

依存関係をたどる際、`#+` と `#-` を含む `:depends-on` のリストを対象の Lisp ごとに読み取る。たとえば ECL と SBCL を対象にすると、`:depends-on (#+ecl "foo" #-ecl "bar")` は ECL 用に `foo`、SBCL 用に `bar` を記録する。クライアントと異なる Lisp 実装を選ぶと、依存パッケージは `$XDG_DATA_HOME/cl-repository/targets/<os>-<arch>-<lisp>/systems/` にインストールされ、子イメージはこのディレクトリを参照する。これにより、プラットフォームや Lisp 実装ごとのオーバーレイが分離される。対象ごとの初回同期ではパッケージを再ダウンロードする場合がある。クライアント自身は引き続き `cl-repository/systems/` を使う。

テストイメージが成功とみなされるのは、終了コード 0 で終わり、`asdf:test-system` が戻った後に完了マーカーを書いた場合だけである。テストの途中で終了コード 0 で終わったイメージは「the test image exited before the test-op finished」（コンディション `test-image-exited-early`）で失敗する。テストが `cl-repo` 自身のプロセスで動くとき（`CL_REPO_TEST_IN_PROCESS=1`、CCL、ECL、ABCL）も `cl-repo` コマンドが同じことを確かめる。`test` を含むコマンドラインでは空のマーカーファイルを作り、`CL_REPO_TEST_MARKER` でその名前を渡してクライアントを子プロセスとして起動する。一番外側の `cl-repo test` がそこに `started` を書き、テストが戻ったら `done` を書く。`started` のまま終了コード 0 で終わると失敗になる。`ci` アクションの test フェーズも同じことを確かめる。

test-op のないシステムは終了コード 0 で終わる。テストを 1 つも実行しなかった test-op は失敗になる (#512)。test-op の実行中にテストフレームワークが「テストなし」の警告を通知すると、test-op が戻っても `cl-repo test` と `ci` アクションは "the test-op ran no tests" で失敗する (コンディション `no-tests-ran`、リスタート `continue`)。この警告は Rove 0.15.1 からエクスポートされる `rove:no-tests-found` で、それより古い Rove では検出されない。対象のコンディションは `*no-tests-conditions*` に並ぶ。プロジェクト外のシステム (テストスイートが一時ディレクトリに書く、またはファイルなしで定義するフィクスチャ) を指す警告は数えない (#603)。

### カバレッジ

```sh
cl-repo test --coverage
cl-repo test --coverage-min 80 --coverage-html coverage/html --coverage-lcov coverage/lcov.info
```

`--coverage` はプロジェクト自身のコードを sb-cover でコンパイルし、ファイルごとと合計のカバレッジを出す: 式（sb-cover 自身の尺度で、HTML レポートと同じ）、分岐、行（LCOV ファイルから）:

```
; cl-repo: coverage
  file                           expressions          branches             lines
  src/codec.lisp                   82.0% (415/506)      78.1% (50/64)        81.1% (167/206)
  src/cjk/big5-table.lisp           0.0% (0/2)             - (0/0)           0.0% (0/1070)
  src/percent.lisp                 94.4% (337/357)      93.5% (43/46)        92.2% (94/102)
  total                            79.0% (2666/3374)    73.0% (273/374)      16.8% (1184/7032)
```

プロジェクト自身のコードとは、テスト対象のシステムまたはそのテストシステムがロードする、checkout 内のすべてのシステムである。テストシステムは数えない: システムの `test-op` の対象（`:in-order-to ((test-op (test-op "foo/tests"))))`）と、`foo/tests` や `foo-test` のような名前。checkout の外の依存は計測しない。カバレッジ用のイメージは専用の fasl ルート `$XDG_CACHE_HOME/common-lisp/cl-repo-coverage/<impl>/` にコンパイルし、checkout は毎回コンパイルし直す。共有の fasl ルートに計測用 fasl は入らない。

見るべき数字は式である。Lisp では行数は粗い: 一つのフォームが多くの行にまたがるので、sb-cover が印を付けなかった 1070 行のテーブルリテラルは 1070 行、式では 2 つになる。ロード時にだけ実行される一部のトップレベルフォーム（`defpackage`、テーブルリテラル）には sb-cover は印を付けない。

`--coverage-min N` は合計の式カバレッジが N パーセント未満ならコマンドを失敗させる（コンディション `coverage-below-minimum`、リスタート `continue`）。`--coverage-html DIR` は sb-cover の HTML レポート（`DIR/cover-index.html`）を、`--coverage-lcov FILE` は Codecov、Coveralls、`genhtml` 用の LCOV ファイルを書く。どれを付けてもカバレッジが有効になる。テストが失敗してもレポートは書かれる。

カバレッジには SBCL 2.6.0 以降（`sb-cover:lcov-report`）と新しいテストイメージが必要である。他の Lisp、古い SBCL、`CL_REPO_TEST_IN_PROCESS=1` では「test --coverage is not supported here: …」（コンディション `coverage-unsupported`）ですぐに失敗する。CI では `test-system.yml` に `coverage: "true"` か `coverage-min` を渡す（[ci.ja.md](ci.ja.md#カバレッジ)）。

## 実行ファイルのバンドル

```sh
cl-repo bundle                    # dist/<name>/<name>
cl-repo bundle my-app --output out/ --compression
cl-repo bundle --gui --log-file my-app.log   # Windows: コンソールウィンドウのないプログラム
```

`bundle` は sync し（`cl-repo.lock` が最新ならそこから）、新しい SBCL イメージでシステムをロードし、システムのエントリポイントを呼ぶ実行ファイルとして保存します。`.asd` では ASDF 自身のスロットで指定します:

```lisp
(defsystem "hello"
  :depends-on ("cli-protocol" "cli-backend-clingon")
  :build-pathname "bin/hello"      ; ファイル名が実行ファイル名（既定: システム名）
  :entry-point "hello:main"
  ;; 任意。上の指定を上書き
  :properties (:cl-repo (:bundle (:name "hello" :compression t))))
```

プログラムはエントリポイントが戻ると終了します: 真なら 0、NIL なら 1。処理されないエラーは backtrace を出して 1 で終了します。コマンドラインは `(uiop:command-line-arguments)` で、SBCL ランタイムはそこからオプションを読みません。`cl-repo init --template app` はこの形のプロジェクトを作ります。

イメージがインストールツリーや checkout から開いたネイティブライブラリ（asdf-native コンポーネント、CFFI）はバンドルにコピーされます: Linux と macOS では `dist/<name>/lib/`、Windows では実行ファイルの隣。起動時にはそこから、保存したイメージで SBCL が開き直すのと同じ順（ビルドの順）で開きます。macOS では Security.framework がシステムの LibreSSL を読み込むため、バンドルの OpenSSL が先でなければなりません。OS のライブラリ（`/usr/lib`、`/System`、`C:\Windows`）と名前だけで開いたものは、実行するマシン上のものを使います。その後、コピーしたライブラリについての CFFI の記録はバンドルのファイルを指すので、自分を読み込み直すライブラリ（`cl+ssl:reload`）もバンドルのコピーを開きます。

コピーしたライブラリが OS の外からリンクしているものも `lib/` に入ります。macOS ではリンクを `@loader_path/<file>` に書き換えます（`install_name_tool` のあと ad hoc の `codesign`）。Linux ではそのライブラリを、それを必要とするものより先に、バンドル内のパスで開きます。SBCL のランタイム自身が OS の外からリンクしているライブラリ（Homebrew の SBCL は Homebrew の `libzstd`）もコピーし、それを `lib/` から見つけるランタイムのコピーから実行ファイルを保存します（macOS: `@executable_path/lib/`、Linux: `patchelf` で `$ORIGIN/lib`、なければ警告）。別の場所で動かすには `dist/<name>/` ディレクトリごとコピーします。ネイティブライブラリがなければ実行ファイル一つがプログラムです。

`bundle` は、それらのライブラリの出どころであるパッケージのライセンスと通知のファイルも `dist/<name>/licenses/<package>/` にコピーします。対象はパッケージのルートにある `LICENSE*`、`COPYING*`、`COPYRIGHT*`、`NOTICE*`、`THIRD-PARTY*` と、`LICENSES/` 以下のすべてです。パッケージとは、ライブラリを含むディレクトリのシステム、または Homebrew の keg です。そのようなファイルがないパッケージのライブラリは、警告に名前が出ます。ビルド済みライブラリの通知を同梱するには、それを配布するパッケージのこれらの場所に置きます。

`--compression`（または `:compression t`）は SBCL が `:sb-core-compression` 付きでビルドされていればコアを圧縮します。そうでなければ警告を出し、圧縮しません。SBCL が必要です（ほかではコンディション `bundle-unsupported`）。`:entry-point` がなければ `bundle-no-entry-point`、ビルドの失敗は `bundle-build-failed`（いずれも `bundle-error`）。

Windows ではコピーした DLL のインポートテーブルをたどります。必要な DLL が隣にあればそれもコピーし、隣にも Windows にもないものは警告に名前が出ます。ライブラリが後から読み込む DLL（`LoadLibrary`、遅延読み込みのインポート）は対象外です。

**ヘルパープログラムとデータファイル。** パッケージの `native/` または `lib/<os>-<arch>/` で、コピーしたライブラリの隣にあるものは、ライブラリと同じディレクトリにコピーされます: プログラム（実行ファイルとスクリプト。実行権限は保たれ、Linux と macOS ではライブラリと同じくリンクを書き換えます）とデータファイルです。ソース、ヘッダ、静的ライブラリ、インポートライブラリ、デバッグ用ファイルはコピーせず、出力の一行に名前を出します。ライセンスファイルは `licenses/` に入ります。実行時、このディレクトリは `(first cffi:*foreign-library-directories*)` です。

**コンソールのない Windows プログラム。** `--gui`（または `:gui t`）は実行ファイルを Windows の GUI サブシステム用に作ります。起動してもコンソールウィンドウは開きません。ほかのシステムでは `bundle.sexp` に記録するだけです。このプログラムには、起動側が渡さないかぎり標準出力がありません。標準ストリームへの書き込みは安全で、どこにも出ません。`--log-file FILE`（または `:log-file "FILE"`）を指定すると、Windows から出力を渡されなかったとき、標準出力と標準エラーに書いたもの（警告と、処理されないエラーの backtrace を含む）をそのファイルに追記します。相対名は `%LOCALAPPDATA%\<name>\` の中です。リダイレクトしたストリーム（`my-app.exe > out.txt`）はそのままです。ファイルを開けなくてもエラーにはなりません。

```lisp
:properties (:cl-repo (:bundle (:gui t :log-file "hello.log")))
```

### ディレクトリの中身

`bundle` が標準出力に最後に出す行はバンドルのディレクトリで、スクリプトから使えます。ここからインストーラやアプリケーションパッケージを作るツールは、次の配置を前提にできます:

| パス | |
|---|---|
| `<name>` または `<name>.exe` | プログラム |
| `lib/`（Linux、macOS）、プログラムの隣（Windows） | ライブラリ、ヘルパープログラム、データファイル |
| `licenses/<package>/` | ライセンスと通知のファイル |
| `bundle.sexp` | マニフェスト |

マニフェストは一つの属性リストです。ファイルはディレクトリからの相対パスの文字列で、区切りは `/` です:

```lisp
(:BUNDLE-FORMAT 1
 :NAME "hello" :SYSTEM "hello" :VERSION "1.0.0"
 :EXECUTABLE "hello.exe"
 :APPLICATION-TYPE :GUI            ; または :CONSOLE
 :OS "windows" :ARCH "amd64"
 :LISP (:TYPE "SBCL" :VERSION "2.6.11")
 :LIBRARIES ("cl-stack-webview.dll")
 :HELPERS ("cl-stack-webview-helper.exe")
 :DATA NIL
 :LICENSES ("licenses/cl-stack-webview/LICENSE"))
```

キーは増えることがあります。既存のキーの意味が変わるときは `:bundle-format` が上がります。

対象外: アイコン、`.app`、AppImage、アーカイブ、インストーラ（このディレクトリから別のツールで作ります）、CCL と ECL。

### ブラウザ向けの Miser ワールド

```sh
cl-repo bundle --target emscripten/wasm32 --miser ../miser --work /tmp/my-app-build
```

`--target emscripten/wasm32` を付けると、`bundle` は実行ファイルの代わりに [Miser](https://github.com/egao1980/miser) のワールドを保存する（[#657](https://github.com/egao1980/cl-repository/issues/657)）。ビルドのソースをターゲット向けにエクスポートし（[別のプラットフォーム向けのビルド](#別のプラットフォーム向けのビルド) を参照。拒否の条件も同じ）、読み取り時の features をターゲットのものにするため Node.js 上の WebAssembly VM でロードし、余分を除いたワールドを保存する。Node.js と、`--miser` に `make release` と `make wasm wasm-worker` を済ませた checkout が必要。Miser 用の `asdf.lisp` は `build/libraries/miser-asdf/` に置くか `--asdf <file>` で指定する。

```lisp
:properties (:cl-repo (:bundle (:name "app"
                                :keep-functions ("my-app:start" "my-app:entry")
                                :strip-level 3
                                :after-load "web/after-load.lisp")))
```

- `:entry-point`（ASDF のものも可）はワールドの toplevel。`:keep-functions` は JavaScript が名前で呼ぶ関数。どちらかが必要（`bundle-no-entry-point`）。
- `:strip-level` または `--strip-level`、0 から 4、既定は 3。Miser の `save-the-world` が取り除く範囲。
- `:after-load`: システムのロード後、ワールドの保存前に VM がロードするプロジェクトのファイル。`cl-user::*bundle-directory*` はバンドルになるディレクトリで、そこに書いたファイル（ロードしたシステムの JavaScript など）はバンドルに入る。
- `--work <dir>` はソースとコンパイル済みファイルを次回のために残す。なければ一時ディレクトリを使い、毎回すべてコンパイルする。ワールドはこれらのディレクトリ名の一部を覚えているので、自分の名前を含まない場所を選ぶ。VM の出力は `log.txt` にあり、VM が失敗すると最後の数行を表示する（`bundle-build-failed`）。Windows ではネットワーク共有ではなくドライブ上のディレクトリにする（`bundle-unsupported`）。プロジェクト、`--miser`、`--output` は別のドライブでもよい。

ディレクトリには `<name>.mir`、`miser-worker.js`、`miser-worker.wasm`、`:after-load` のファイル、`bundle.sexp` が入る。マニフェストは `:EXECUTABLE NIL`、`:OS "emscripten"`、`:ARCH "wasm32"` で、`:LIBRARIES`、`:HELPERS`、`:LICENSES` の代わりに `:WORLD`、`:ENTRY-POINT`、`:KEEP-FUNCTIONS`、`:VM`（ファイル）、`:DATA`（その他のファイル）、`:PACKAGES`（各パッケージの名前とバージョン）を持つ。ページ、worker スクリプト、service worker はアプリケーション側で用意する。ファイルがあるのに `bundle.sexp` がない出力ディレクトリは拒否される（`export-directory-in-use`）。

## Lisp の実行

`cl-repo run -- <command…>` は sync してからコマンドを実行する。Lisp（ros、sbcl、ccl、ecl、abcl）は source registry を設定済みの状態で起動し、`CL_SOURCE_REGISTRY` はエクスポートしない。`cl-repo ros …` は `cl-repo run -- ros …` の短縮形（他の Lisp も同様）。先頭の `--system NAME` / `--overlay NAME` は cl-repo のオプションで、それ以降は `--help` や `ros run` も含めてそのまま Lisp に渡す。`cl-repo ros` は Roswell を `+Q`（Quicklisp なし）で起動する。プロジェクトのレジストリにないシステムは Roswell の Quicklisp dist から読み込まれず、ロードに失敗する。引数に `-Q` を入れると Quicklisp が再び有効になる。

**エラーは非ゼロで終了する。** stdin が端末でないとき（CI、パイプ、`</dev/null`）、`cl-repo run` / `cl-repo ros` が起動する Lisp ではデバッガが無効になる。処理されないエラーは表示され（SBCL ではバックトレース付き）、終了コード 1 で終わる（#413）。以前はデバッガが EOF を読んで終了コード 0 で終わり、失敗した CI ステップが成功扱いになっていた。端末ではデバッガはそのまま。`CL_REPO_DEBUGGER=1` はどこでもデバッガを残し、`CL_REPO_DEBUGGER=0` はどこでも無効にする。

**Windows の終了コード。** `cl-repo run` はコマンドの終了コードで終了します。`cl-repo.cmd` は 32 ビットすべてを渡すので、クラッシュ（`-1073740791`、0xC0000409）とテストの失敗を区別できます (#614)。Git Bash は終了コードの 8 ビットしか読まないため、`cl-repo run` はそれより大きいコードを標準エラー出力に表示し、0 以外で終了します。0.52.0 より前にインストールした `cl-repo.cmd` は `install.sh` をもう一度実行してください。

**子 Lisp はイメージの設定を受け継ぐ。** `cl-repo test`（テストイメージ、または `CL_REPO_TEST_IN_PROCESS=1` のときのクライアント自身のプロセス）と `cl-repo run` は `CL_REPO_IMAGE_SETUP` に、イメージの設定フォーム（ASDF、fasl ルートとそのロック、quiet-deps、ソースレジストリ、自前のコピー）を持つ Lisp ファイルを設定する（#527）。`cl-repo run` のファイルには、デバッガの切り替え（#413）も含めて実行イメージの起動フォームがそのまま入る。テストやコマンドが起動する Lisp はそれをロードすれば同じシステムと fasl が見える。クライアントのパッケージは要らず、2 回ロードしても害はない：

```lisp
(require :asdf)
(load (uiop:getenv "CL_REPO_IMAGE_SETUP"))
```

ファイルは `$XDG_CACHE_HOME/common-lisp/cl-repo/image-setup/<sha256>.lisp` にあり、1 行に 1 フォーム（`cl-repository-client/project:image-setup-file`）。


## バージョン

`cl-repo version` は `:version` を表示し、`cl-repo version 1.4.0` で設定、`cl-repo version --bump major|minor|patch|revision` で上げる（`revision` は上流リリースへの4番目: `3.5.9` → `3.5.9.1`）。`.asd` のバージョン文字列だけが変わり、ファイル内のコードは評価しない。`:version` が文字列リテラルでない、二重にある、`#+`/`#-` に依存する場合は拒否し、ファイルは変更しない。`--system foo/bar` で別の `defsystem` を選ぶ。公開ワークフローは `cl-repo version "$V"` を使い、`sed` や同期スクリプトは不要。

`cl-repo --version`（または `-V`）はクライアント自身を表示する。そのディレクトリのインストール元のリリースとディレクトリで、`cl-repo 0.27.73 (/home/me/.cl-repository-client.releases/20261204T143713Z.PTmAet/cl-oci-0.27.73/)` のようになる。checkout から実行したクライアントは `unknown version` と表示する。

## 公開

プロジェクトのディレクトリで `cl-repo lint` を実行すると、オフラインでランチャーを確認できます。
ソースパッケージ内の拡張子のない実行ファイルごとに、同じディレクトリで
同名の `.cmd`、`.bat`、`.ps1`、`.exe`、`.ros` のいずれかを探します。
大文字と小文字は区別しません。例えば `bin/tool` には `bin/tool.cmd` が対応します。

`cl-repo publish` もソースを送信する前に同じ確認を行います。
Windows 用のファイルがない場合、どちらのコマンドも既定では警告を表示します。
`cl-repo lint --strict` または `cl-repo publish --strict` を使うとエラーで終了します。
この確認でパッケージの内容は変わりません。

Windows 上、オーバーレイのみの公開、`imports/` 以下のディレクトリ、サードパーティのソースは確認の対象外です。
`PKG_QLFILE` が `imports/` 以下を指す場合、Git のリモートに `upstream` がある場合、
またはローカルの GitHub Actions イベントで `repository.fork` が `true` の場合に
サードパーティと判定します。アーカイブや `origin` しかないクローンでは判定できないことがあります。
そのようなサードパーティのソースでは、どちらのコマンドにも `--third-party` を付けて確認を省略できます。

Platform overlays は加算的です。先に pure-Lisp パッケージを公開し、後から platform-specific overlays を追加できます（例: 異なる OS/arch runner の CI job）。

1. **ソースのみパッケージを公開**（universal manifest、overlay なし）:

```lisp
(defsystem "my-cffi-lib"
  :version "1.0.0"
  :depends-on ("cffi")
  :components (...))
```

```sh
cl-repo publish my-cffi-lib --registry ghcr.io --namespace my-org/my-project
```

push には [プライベートパッケージ](#プライベートパッケージ) と同じ認証情報を使います: `CL_REPO_REGISTRY_TOKEN`（ghcr.io では `write:packages` 付きのトークン）、`GITHUB_TOKEN` + `GITHUB_ACTOR`、または `docker login`。どれもなければ `cl-repo` は警告して匿名で push します。ローカルレジストリは受け付けますが、ghcr.io は 401 を返します。

2. **各対象プラットフォームでネイティブライブラリをビルド**（CI またはローカル）。

3. **overlay を `.asd` に書き、そのあと公開する。** `add-overlay` はファイルだけを、しかもその overlay 1 つだけを編集する（ほかの overlay・`#.`・コメント・`#+`・レイアウトはそのまま）。フラグなしはこのマシンの os と arch。`--os` / `--arch` / `--lisp` のどれかを渡すと、渡した部分だけがキーになる（値なしはそのマシン）。成果物は `lib/<key>/`、grovel は `grovel/<key>/`。

```sh
cl-repo add-overlay --os linux --arch amd64
cl-repo add-overlay --lisp ecl
cl-repo publish
cl-repo publish --overlay
```

`publish` はソースマニフェストと、ファイルがある overlay をすべて push する。`publish --overlay` はソースを飛ばし、このマシンに一番具体的な overlay を push する。`publish --overlay cuda` はその名前の overlay。`sync` は名前のない一致 overlay を、汎用から具体へ積む。`cuda` のような名前は `cl-repo sync --overlay cuda` まで入らない。

複数のシステムを提供するパッケージは、まず自身のリポジトリに push され、次にスラッシュのない各提供名のリポジトリに同じタグでマウントされ、各名前に `latest` アンカーが付く（[spec.md](spec.md#cross-repo-blob-mounting-for-multi-system-packages)）。マウントの前に packager はそのタグに今何が入っているかを読む。別パッケージのイメージが入ったタグは警告付きで飛ばし、その名前の `latest` アンカーもそのまま残す。`CL_REPO_FORCE_ALIASES=1`（または `cl-repository-packager/publisher:*force-aliases*`）を設定するとそれでもマウントするが、提供名自身のリリースは決して上書きしない。

パッケージの依存関係は主システムのものです。同じ `.asd` のセカンダリシステム（`foo/acp`）がさらに依存を必要とする場合は、ここに列挙するとインストール時にその依存も入ります:

```lisp
(defsystem "foo"
  :properties (:cl-repo (:install (:with ("foo/acp"))))   ; (:with :all) ならテスト以外の全セカンダリ
  ...)
```

`cl-repo publish foo/acp` はパッケージ `foo` を、`foo` と `foo/acp` の依存関係付きで公開します。

## 古いバージョンの削除

`cl-repo install` と `sync` はストアからバージョンを削除しません。`cl-repo prune` はもう使われていないバージョンとその容量を表示し、`cl-repo prune --delete` で削除します。own overlay が `own-overlay/systems/` にインストールした公開済みのコピーも対象で、システムごとに最新のものを残します。

`prune` はソースディレクトリが消えたコンパイル済みファイルも一覧にし、cl-repo と通常の ASDF のキャッシュを容量とともに別々に表示します。`--delete` はこれらのファイルと空になったディレクトリを削除します。最上位のディレクトリがない場合や `/Volumes`、`/mnt`、`/media` のボリュームが見つからない場合はスキップします。`--dry-run` を指定すると削除しません。

ABCL では各イメージが fasl の専用コピーを読み込み、終了時に削除します。強制終了されたイメージのコピーと、Windows で終了時にまだ開いていたコピーは、次の ABCL イメージがシステムを読み込むときに削除します。`prune` は 0.51.0 以前のクライアントが一時ディレクトリに残したコピーも一覧にします。

```sh
cl-repo prune                         # 表示のみ
cl-repo prune --lock ../other-project # そのプロジェクトの lock にあるものも残す
cl-repo prune --delete
```

残すもの: 各システムの最新バージョン（ASDF が読み込むもの）、最後にインストールされたバージョン、カレントディレクトリと各 `--lock <ファイルまたはプロジェクトディレクトリ>` の `cl-repo.lock`・`qlfile.lock`・`qlfile` にあるバージョン、実行中のクライアントを構成するバージョン。sync 済みのプロジェクトは `cl-repo.lock` にバージョンが記録されています。別の場所のプロジェクトは `--lock` で指定してください。削除したバージョンと一緒に、それだけが必要としていた provides リンク（`systems/X -> systems/NAME/`）、`$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/` の fasl も削除されます。修復で `replaced/` に移されたツリーと、1 日より古い `staging/` のツリー（失敗したインストール）も表示し、`--delete` で削除します。`--delete` に `--dry-run` を付けると表示のみです。`cl-repo gc` は同じコマンドです。クライアント自身のリリース（`~/.cl-repository-client.releases/`）には触れません。古いものは `install.sh` が削除します。

## プライベートパッケージ

`cl-repo` はレジストリのホストに対する認証情報が見つからない限り、匿名で pull します。最初に当てはまるソースが使われます。

| ソース | 送信先 | ユーザー名 |
|---|---|---|
| `CL_REPO_REGISTRY_TOKEN` | `CL_REPO_REGISTRY_HOST` のホスト（カンマ区切り、既定は `ghcr.io`） | `CL_REPO_REGISTRY_USERNAME`、既定は `x-access-token` |
| `GITHUB_TOKEN` と `GITHUB_ACTOR`（GitHub Actions が両方を設定） | `ghcr.io` のみ | `GITHUB_ACTOR` |
| Docker の `config.json`（`$DOCKER_CONFIG`、なければ `~/.docker`）の `auths`。`docker login` が書く形式 | そのエントリのホスト | エントリのもの |

空の変数は未設定として扱います。credential helper（`credsStore`、`credHelpers`）は読みません。代わりに `CL_REPO_REGISTRY_TOKEN` を使ってください。認証情報はレジストリのトークンエンドポイント（Basic 認証を求めるレジストリならレジストリ自身）にだけ送られ、他のホストには送られず、表示されることもありません。レジストリが拒否すると、`cl-repo` は変数名またはファイル名（値ではなく）を示すエラーで停止します。匿名 pull へのフォールバックはしません。フォールバックするとプライベートパッケージが「存在しない」と報告されるためです。匿名で pull するには変数を外してください。`cl-repo publish` も同じ認証情報で push します。`sync` / `test` が不足した依存を公開する場合は匿名のままです。

ローカルでは GitHub CLI を使います（トークンには `read:packages` が必要）。

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

CI については [ci.ja.md](ci.ja.md#ci-でのプライベートパッケージ) を参照してください。

## ネットワーク

**HTTP.** レジストリ通信は `http-protocol` 上の cl-stack 非同期バックエンド（`http-backend-async` × `event-backend-libuv`、TLS は `cl-stack-ssl`）を、そのスタックがロードできる場合に使用し、できない場合は `http-backend-dexador` を使います。`CL_REPO_HTTP_BACKEND=async|dexador|auto` で選択を強制できます。`setup-client` がネイティブオーバーレイをインストールできるようになるまで、CI イメージには dexador が残ります。ブロブ 1 つの GET / PUT は本体を含めて最大 3600 秒です（`CL_REPO_BLOB_TIMEOUT=<秒>`）。

**キャッシュ。** 1 回の sync または install の間、タグ一覧・設定・マニフェスト・トークンのキャッシュを共有します。非同期バックエンドでは、レジストリへの問い合わせを 1 つのイベントループ上で最大 50 件同時に送ります（`CL_REPO_FETCH_JOBS`、1 なら 1 件ずつ）。1 回の sync または install は、そのループと接続をすべての問い合わせで使い続けます。パッケージの設定は実行をまたいで `$XDG_CACHE_HOME/cl-repository/configs/` に保存されます（`CL_REPO_CONFIG_CACHE=<ディレクトリ>` で場所を変更、`off` で無効化）。保存されたエントリは、そのタグへの HEAD が保存時と同じダイジェストを返したときだけ使われます。同じ場所の `dependencies.sexp` には、各パッケージを最後に読んだときの依存先を記録します。次の解決ではそれらをまとめて問い合わせますが、答えは常にレジストリから取ります。取得したマニフェスト・設定・レイヤーは `$XDG_CACHE_HOME/cl-repository/oci/` に保存されるので、修復や別のストアへのインストールで同じものを再びダウンロードしません。ファイルは OCI image layout や oras のキャッシュと同じ `blobs/sha256/<hex>` です。`ORAS_CACHE` があればそのディレクトリを使い、oras と共有します。`CL_REPO_BLOB_CACHE=<ディレクトリ>` で別の場所を指定、`off` で保存しません。使うたびにダイジェストを確認し、壊れたファイルは取得し直します。`cl-repo prune --delete` は cl-repo 自身のディレクトリから 30 日より古いファイルを削除し、`ORAS_CACHE` や `CL_REPO_BLOB_CACHE` で指定した場所には触れません。bearer トークンは、レジストリが受け付ければ 1 つを全リポジトリで、そうでなければリポジトリごとに使い、有効な間再利用します（`CL_REPO_TOKEN_CACHE=0` で無効）。`CL_REPO_TRACE_HTTP=1` を設定すると、レジストリへの各リクエストを stderr に記録します。

**オフライン。** 再試行は応答するレジストリのためのものです。応答のなかったリクエストは、そのレジストリがこの実行中にすでに応答している場合にだけ再試行します（1、2、4 秒後）。まだ応答していないレジストリへの試行は 1 回だけで、失敗すると cl-repo はそのレジストリを到達不能とみなし、以後 60 秒間はそこへのリクエストを送らずにすぐ失敗させます（コンディション `registry-unreachable`、`registry-transport-error` のサブタイプ）。ログに出るのはレジストリごとに 1 回です。接続にかける時間は最大 10 秒です（`CL_REPO_CONNECT_TIMEOUT=<秒>`、`0` ならリクエスト全体のタイムアウトに任せる）。パケットを黙って捨てるネットワークでも、この時間で失敗します。ネットワークがないとき、依存関係がすべてインストール済みの sync は 1 回の失敗したリクエストのあとインストール済みのバージョンを使います。インストールされていないパッケージが必要な sync はすぐに失敗し、そのパッケージと到達できないレジストリを示します。現在の `cl-repo.lock` のエントリがすべてインストール済みなら、sync はリクエストを 1 件も送りません。

**混雑したレジストリ。** レジストリが 408、429、500、502、503、504 を返したとき、また PUT や POST に応答がなかったときは、最大 4 回まで送り直します（`CL_REPO_REGISTRY_RETRIES=<回数>`、`0` なら送り直さない）。待ち時間は 1 秒から倍々に最大 30 秒まで延び、少しランダムに揺らします。レジストリが `Retry-After` を返したときはそれに従います（最大 120 秒）。公開も対象です。ブロブはダイジェストへ、マニフェストはタグまたはダイジェストへ送るので、送り直しても安全です。認証エラーやその他の 4xx は再試行しません。再試行を使い切ると、エラーはリクエスト、URL、ステータスを示します（コンディション `registry-transient-error`、`registry-error` のサブタイプ、`retry` リスタート付き）。

## OCICL パッケージの読み込み

`cl-repo` は [OCICL](https://github.com/ocicl/ocicl) registry（`ghcr.io/ocicl/*`）からも pull できます。OCICL namespace を `:type :ocicl` で登録します:

```lisp
(asdf:load-system "cl-repository-client")
(cl-repo:add-registry "https://ghcr.io" :namespace "ocicl" :type :ocicl)
(cl-repo:load-system "alexandria")
```

`cl-repo` と OCICL の registry は混在可能で、クライアントは登録順に探索します:

```lisp
(cl-repo:add-registry "https://ghcr.io" :namespace "my-org/my-project")          ; cl-repo 形式（GitHub デフォルト）
(cl-repo:add-registry "https://ghcr.io" :namespace "ocicl" :type :ocicl)          ; OCICL 形式
(cl-repo:load-system "alexandria")  ; まず cl-repo を試し、見つからなければ OCICL
```

OCICL との差異（empty config blobs、tarball prefix stripping、date-commit version tags）は自動処理されます。

`cl-repo` パッケージ自体も OCICL 互換です。source layer は `<name>-<version>/` root prefix と対応 title（`<name>-<version>.tar.gz`）を持つため、OCICL クライアントで直接利用できます。

## システム保護

稼働中の Lisp イメージ（例: Swank/SLIME や Slynk/SLY で接続中）で特定システムを更新すると、アクティブな接続が切断される可能性があります。`cl-repository-client` はデフォルトで有効な 2 つの保護メカニズムを提供します:

**1. プレフィックスベース保護** -- `*protected-system-prefixes*`（デフォルト: `("swank" "slynk")`）に一致するシステムは、対応パッケージがイメージ内に存在する場合スキップされます。メインシステムとすべてのサブシステム（例: `swank/sbcl`、`slynk/mrepl`）をカバーします。

**2. ロード済みシステムのスナップショット** -- `load-system` または `update` の初回使用時に、現在登録されている全 ASDF システムのスナップショットが取得されます。これらのシステムは更新・再インストールされません。`*protect-loaded-systems*`（デフォルト: `T`）で制御します。

```lisp
;; Programmatic API
(setf cl-repo:*protected-system-prefixes* '("swank" "slynk" "my-server"))
(setf cl-repo:*protect-loaded-systems* t)     ; デフォルト
(cl-repo:snapshot-loaded-systems)              ; 明示的スナップショット（通常は自動）
```

CLI: `--protect`（繰り返し指定可）でプレフィックスを追加:

```sh
cl-repo update --protect hunchentoot --protect my-app
cl-repo load alexandria --protect swank
```

`--force` ですべての保護を無効化し、強制更新できます。

## 環境変数

| 変数 | 効果 |
|---|---|
| `CL_REPO_VERBOSE=1` | クライアントのビルド出力と依存のコンパイラ note を表示 |
| `CL_REPO_DEBUGGER` | `1` で `cl-repo run` / `ros` が起動する Lisp のデバッガを残し、`0` で無効にする。未設定なら stdin が端末のときだけ残す（[Lisp の実行](#lisp-の実行)） |
| `CL_REPO_TEST_IN_PROCESS=1` | `cl-repo test` をクライアントのイメージ内で実行 |
| `CL_REPO_IMAGE_SETUP` | `cl-repo test` / `cl-repo run` が設定する：子 Lisp が `load` するイメージの設定ファイル（[Lisp の実行](#lisp-の実行)） |
| `CL_REPO_TEST_MARKER` | `test` のとき `cl-repo` コマンドが設定する完了マーカーファイル |
| `CL_REPO_DYNAMIC_SPACE_MB` | クライアントとテストイメージの SBCL ヒープの既定値（4096 MB） |
| `CL_REPO_HOST_LISP` | クライアントを動かす Miser の実行ファイル。`roswell` なら Roswell の既定の Lisp |
| `CL_REPO_HTTP_BACKEND` | `async`、`dexador`、`auto` |
| `CL_REPO_FETCH_JOBS` | 非同期バックエンドでの同時問い合わせ数（既定 50） |
| `CL_REPO_CONFIG_CACHE` | パッケージ設定キャッシュのディレクトリ、または `off` |
| `CL_REPO_BLOB_CACHE` | レイヤーキャッシュのディレクトリ、または `off`（既定は `ORAS_CACHE`、なければ `$XDG_CACHE_HOME/cl-repository/oci/`） |
| `CL_REPO_TOKEN_CACHE=0` | bearer トークンを再利用しない |
| `CL_REPO_TRACE_HTTP=1` | レジストリへの各リクエストを stderr に記録 |
| `CL_REPO_CONNECT_TIMEOUT` | 接続の秒数（既定 10） |
| `CL_REPO_BLOB_TIMEOUT` | ブロブ 1 つの GET / PUT の秒数（既定 3600） |
| `CL_REPO_REGISTRY_RETRIES` | 混雑したレジストリへの再試行回数（既定 4） |
| `CL_REPO_REGISTRY_TOKEN`、`CL_REPO_REGISTRY_HOST`、`CL_REPO_REGISTRY_USERNAME` | 認証情報（[プライベートパッケージ](#プライベートパッケージ)） |
| `CL_REPO_FORCE_ALIASES=1` | 公開: 別パッケージが入ったタグの提供名にもマウントする |
| `CL_REPO_CLIENT_TREE` | `install`、`accept`、`error`: クライアント自身のツリーに `cl-repo.lock` と別のバージョンがあるときの sync の動作（[クライアント自身のツリーのパッケージ](#クライアント自身のツリーのパッケージ)）。デフォルトは `error`。`ci` アクションでは `accept`（lock は書かない） |
| `CL_REPO_FULL_RESCAN` | 何か値を設定すると、0.27.74 より前と同じく、インストールのたびにストア全体を走査する（既定ではインストールした新しいディレクトリだけを登録する）。`.asd` ファイルの一覧も使わない（#638） |
| `XDG_DATA_HOME`、`XDG_CACHE_HOME` | ストアとキャッシュの場所 |
| `CL_REPOSITORY_DEST`、`CL_REPO_BIN_DIR`、`CL_REPOSITORY_CLIENT_VERSION`、`CL_REPOSITORY_REF` | `install.sh`（[クライアントのインストール](#クライアントのインストール)） |
| `CL_REPOSITORY_PLATFORM`、`CL_REPOSITORY_LISP` | `setup-client.sh`：ネイティブ overlay のプラットフォーム、またはそれを尋ねる Roswell の Lisp（[oras でクライアントを入れる](#oras-でクライアントを入れる)） |
| `CL_REPO_CLIENT_PREBUILT=false` | CI の action `setup-client` / `setup-lisp`：ビルド済みクライアントではなくクライアントのソースツリーを pull する（[oras でクライアントを入れる](#oras-でクライアントを入れる)） |

`ci` アクションは独自の変数（`CL_REPO_CI_PHASE`、`CL_REPO_SYSTEM`、`CL_REPO_CI_WITH` など）を読みます。[`.github/actions/ci`](../.github/actions/ci/) を参照してください。
