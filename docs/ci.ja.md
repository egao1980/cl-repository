# cl-repo を使った CI

言語版: English (`ci.md`), Russian (`ci.ru.md`), Japanese (`ci.ja.md`)。

`cl-repo` でインストール・テスト・公開を行うプロジェクト向けの、このリポジトリの GitHub Actions workflow と action です。クライアント自体は [reference.ja.md](reference.ja.md) にあります。

## 用意された workflow

`ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp` をコピーしないでください。パッケージと CI 追加分は `.asd`（`:depends-on` + `:properties (:cl-repo …)`）に置きます。足りないときだけ `scripts/ci/` フック。

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

| Workflow | 用途 |
|---|---|
| `test-system.yml` | SBCL で `cl-repo sync` のあと `cl-repo test` |
| `test-system-impl.yml` | 同じことを ECL、CCL、ABCL で |
| `publish-source.yml` | ソースのみのパッケージを公開 |
| `publish-native-package.yml` | ネイティブ overlay 付きのパッケージを公開（[ci-native-publish.ja.md](ci-native-publish.ja.md)） |

`test-system.yml` / `publish-source.yml` の Ubuntu job は
`ghcr.io/egao1980/cl-repository/ci-base`（Roswell + SBCL + クライアント済み）で走ります。
これは `jobs.<id>.container` であり Docker コンテナアクションではありません。
クライアントのリリースごとにそのバージョンで再ビルドされ、`client-<version>` タグが付く（タグとローカルビルドは [docker/ci-base](../docker/ci-base/README.md)）。
macOS / Windows は job container 非対応なので VM 上でインストールします（キャッシュあり）。

**クライアントはビルド済み。** VM 上（macOS、Windows、`ci-image` なしの Ubuntu）では `setup-lisp` がビルド済みクライアント `cl-repo-bin:<version>-<os>-<arch>` を pull します。クライアント、その bootstrap 依存、それらの fasl を 1 回の pull で取り、digest でキャッシュします。ソースツリーを pull するのは、クライアントをビルドする cl-repository 自身のジョブだけです（`prebuilt: "false"`）。他の Lisp も同じツリーを使い、クライアントを一度だけコンパイルします。詳細：[oras でクライアントを入れる](reference.ja.md#oras-でクライアントを入れる)。

**依存キャッシュ。** `test-system.yml` と `test-system-impl.yml` はインストール済みシステムを fasl ごとキャッシュします（[dep-cache](../.github/actions/dep-cache/README.md)）。完全一致のキーがないジョブは、同じ OS、アーキテクチャ、Lisp バージョン、ci-base イメージの最新キャッシュを復元します。同じ日、それ以前の日、それ以前のクライアントバージョンの順です。別のホームディレクトリで作られたキャッシュからはシステムだけを使い、コンパイルし直します（#606）。プロジェクト自身の fasl はキャッシュしません。毎回、checkout からプロジェクトのシステムとテストシステムをコンパイルします（#461）。

## カバレッジ

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    with:
      coverage: "true"      # ログに集計、coverage-<os> アーティファクト
      coverage-min: "80"    # 任意: 合計の式カバレッジが 80% 未満なら失敗
```

テストのステップは `cl-repo test --coverage` を実行する（SBCL 2.6+、クライアント 0.28.0+）。各 OS がカバレッジの集計を出し、`coverage/lcov.info` と `coverage/html/` をアーティファクト `coverage-<os>`（Linux、macOS、Windows）としてアップロードする。`coverage-min` だけでもカバレッジが有効になる。自分のジョブでは `ci` アクションの test フェーズに `coverage` / `coverage-min` を渡す。詳細: [reference.ja.md](reference.ja.md#カバレッジ)。

## クライアントツリーの lock エントリ

`cl-repo.lock` は、プロジェクトがクライアント自身のツリーからロードするパッケージを `:client-tree t` 付きで、lock を書いたクライアントのバージョンで記録する。CI のクライアントは `latest` に従うので、開発マシンの lock はランナーのクライアントと別のバージョンを指すことが多い。CI では、用意された workflow と `ci` アクションはそのときランナーのコピーを使う（`CL_REPO_CLIENT_TREE=accept`）。ジョブは失敗せず、lock のバージョンもインストールせず、checkout の `cl-repo.lock` も書き換えない。ローカルの `cl-repo sync` は、デフォルトでは今まで通り `client-tree-version-mismatch` で止まる。ランナーのコピーが依存の `:version` の下限に届かないときは、lock のバージョンをインストールする（[#620](https://github.com/egao1980/cl-repository/issues/620)）。

変えるには `client-tree: install`（lock のバージョンをインストール）か `client-tree: error` を `test-system.yml`、`test-system-impl.yml`、`publish-source.yml` または `ci` アクションに渡す。自分のジョブでは `env:` に `CL_REPO_CLIENT_TREE` を置いてもよい。アクションの入力が優先される。詳細: [reference.ja.md](reference.ja.md#クライアント自身のツリーのパッケージ)。

## レジストリに既にあるバージョン

`publish-source.yml` と `ci` action の publish フェーズは、レジストリに既にあるバージョンには触れません。ログに `already on the registry: not publishing it again` と出て、ジョブは成功します。再ビルドはバイト単位で同一にならないため、もう一度 push するとクライアントが記録した digest が変わってしまいます。そのため複数システムのリポジトリは、リリースごとに全システムを publish しても、バージョンを上げたものだけが push されます。意図して再 publish するには `force: true` を渡します (packager の修正後など)。

## 他の処理系

他の処理系（ECL / CCL / ABCL）は `test-system-impl.yml` を使います。同じ
install/test フェーズを VM 上で実行し、処理系は Roswell がインストール・キャッシュします。
ECL の既定は `26.5.5`（cl-stack-mobile のピン）です:

```yaml
jobs:
  test-ecl:
    uses: egao1980/cl-repository/.github/workflows/test-system-impl.yml@main
    with:
      lisp: ecl            # または ccl-bin / abcl-bin（CFFI 用に JNA を接続済み）
      uv: "true"           # 任意: uv を PATH に置く
      env: |               # 任意: install と test に渡す NAME=VALUE 行
        UV_PYTHON_PREFERENCE=only-managed
```

`uv`、`coursier`、`maven`、`env` の入力は `test-system.yml` と同じで、既定値も同じです。加えて、サブディレクトリのプロジェクト用に `working-directory` があります。OS マトリクスはありません。1 回の呼び出しで 1 ジョブ、`runs-on`（既定 `ubuntu-latest`）で動きます。macOS は self-hosted Mac に自動では振り分けられません。そのラベル（`cl-fallback`）を `runs-on` に渡してください。

動く場所:

| `lisp:` | `ubuntu-latest` | self-hosted macOS | `macos-latest` | `windows-latest` |
|---|---|---|---|---|
| `ecl` | はい、CI で使用中。ビルド依存は apt から。ECL はソースから一度ビルド（約 6 分）してキャッシュ | ECL がそこに既にインストール済みの場合のみ | 未検証: ビルド依存のステップがない | 未検証: Roswell は configure/make で ECL をビルドする |
| `ccl-bin` | はい、CI で使用中 | CCL がそこに既にインストール済みの場合のみ | 未検証 | 未検証 |
| `abcl-bin` | はい、CI で使用中。JDK 21、JNA の jar をキャッシュ | ABCL がそこに既にインストール済みの場合のみ | 未検証 | 未検証: JNA の `CLASSPATH` は `:` で連結されるが、Windows では `;` が必要 |

self-hosted ランナーでは workflow は Lisp をインストールしません。その `~/.roswell` は他のジョブと共有されています（#314）。インストール済みのものを `ros -L` で動かします。

## 自分でジョブを組む

```yaml
permissions:
  contents: read
  packages: read
# Ubuntu のみ。macos/windows では container: を外す。
container: ghcr.io/egao1980/cl-repository/ci-base:latest
defaults:
  run: { shell: bash }
steps:
  - uses: actions/checkout@v5
  - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
  - uses: egao1980/cl-repository/.github/actions/ci@main
    with: { phase: install }
  - uses: egao1980/cl-repository/.github/actions/ci@main
    with: { phase: test }
```

詳細: [`.github/actions/ci`](../.github/actions/ci/)。test フェーズは、テストが完了マーカー（`CL_REPO_CI_TEST_MARKER`）を書いたときだけ成功します。CCL、ECL、ABCL ではテストがクライアントのプロセス内で動き、途中で終了コード 0 で終わっても失敗になります。

`setup-lisp` はクライアントを runner に置き、`CL_SOURCE_REGISTRY` は export しない。素の VM では `setup-client` + `setup-roswell` を呼び、`~/.roswell` と `.cl-repository` をキャッシュする（クライアントのキーは解決済み semver。`:latest` エイリアスは使わない）。`setup-client` は `ghcr.io/egao1980/cl-repository/cl-repository-client:latest`（system-name **anchor**）→ アノテーションの semver → `oras pull` する。**Lisp クライアントの版としてこのリポジトリの git タグをピンしない。** `version` は OCI 成果物を凍結するときだけ渡す。クライアントが必要な **各 job** で `setup-lisp` を呼ぶ（runner のディスクは共有されない）。そのあと `cl-repo sync` と `cl-repo test` を実行する。

### マトリクスから公開

```yaml
permissions:
  packages: write

jobs:
  publish-source:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
      - run: cl-repo publish
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}  # push credentials (GITHUB_ACTOR is set)

  add-overlay:
    needs: publish-source
    strategy:
      matrix:
        include:
          - os: linux
            arch: amd64
            runner: ubuntu-latest
            lib: lib/linux-amd64/libfoo.so
          - os: darwin
            arch: arm64
            runner: macos-14
            lib: lib/darwin-arm64/libfoo.dylib
    runs-on: ${{ matrix.runner }}
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
      - run: make native
      - run: cl-repo add-overlay --os ${{ matrix.os }} --arch ${{ matrix.arch }}
      - run: cl-repo publish --overlay
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}  # push credentials (GITHUB_ACTOR is set)
```

インストール時にはクライアントが適切な overlay を自動選択します。pure-Lisp システムは overlay を完全にスキップします。並列マトリクス → アーティファクト → 1 回の公開という形（grpc / cl-stack-ssl 方式）には `egao1980/cl-repository/.github/workflows/publish-native-package.yml@main` を呼びます。呼び出し側が `native-<os>-<arch>` アーティファクトをビルドし、再利用ジョブが Lisp ソースを並べ、overlay をパッケージ化して `ghcr.io/<owner>/cl-systems/<package>:<version>` に push します。[ci-native-publish.ja.md](ci-native-publish.ja.md) を参照。

## CI でのプライベートパッケージ

CI（`test-system.yml`、`test-system-impl.yml`、`ci` action）では job の `GITHUB_TOKEN`（`permissions: packages: read`）で `ghcr.io` から pull します。これは公開パッケージを読めます。プライベートパッケージは、そのパッケージが呼び出し元リポジトリにアクセスを許可した後に読めます。パッケージのページで **Package settings → Manage Actions access → Add repository** を開き、ロール *Read* を選びます。パッケージがアクセスを許可できない場合（別アカウントの所有など）は、`read:packages` を持つ personal access token をシークレットに保存し、`registry-token` として渡します。workflow はそれを `CL_REPO_REGISTRY_TOKEN` に設定し、`GITHUB_TOKEN` より先に使います。

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    secrets:
      registry-token: ${{ secrets.PACKAGES_READ_TOKEN }}
```

独自のステップでは `env:` に `CL_REPO_REGISTRY_TOKEN` を設定してください。認証情報のソースの順番は [reference.ja.md](reference.ja.md#プライベートパッケージ) にあります。

テスト自体にはトークンを渡さない。`cl-repo test` は sync のためにトークンを読み、テスト用イメージは `GITHUB_TOKEN` と `CL_REPO_REGISTRY_TOKEN` なしで起動する（#602）。プライベートパッケージを pull するテストには `test-token: "true"` が必要（`test-system.yml`、`test-system-impl.yml`、`ci` アクション）。

## macOS: self-hosted を優先

egao1980 のリポジトリの macOS ジョブはまず self-hosted Mac で実行し、それが使えないときだけ hosted macOS を使います（#253）。小さな Linux ジョブ `route` が Mac の heartbeat を読み、`macos-latest` を self-hosted ラベル（`[self-hosted, macOS, ARM64, cl-fallback]`）に置き換えるか、そのままにします。Mac 上のディスパッチャ（ジョブごとに runner を起動する）は、GitHub に届く間 60 秒ごとに heartbeat を書き直します。10 分より古い heartbeat（入力 `max-age-minutes`）、または heartbeat がない・読めないときは hosted macOS に回します。フォークからの pull request は常に hosted macOS です。リポジトリ変数 `SELF_HOSTED_MACOS=false` なら hosted のみ、`SELF_HOSTED_MACOS=true` なら他のオーナーのリポジトリでも有効になります。`test-system.yml` はこれを自動で行います。独自の macOS ジョブを持つ workflow は [`.github/actions/macos-runner`](../.github/actions/macos-runner/action.yml) で同じ規則を使います:

```yaml
jobs:
  route:
    runs-on: ubuntu-latest
    outputs:
      map: ${{ steps.mac.outputs.map }}
    steps:
      - id: mac
        uses: egao1980/cl-repository/.github/actions/macos-runner@main
        with:
          mode: ${{ vars.SELF_HOSTED_MACOS }}
  build:
    needs: route
    runs-on: ${{ fromJSON(needs.route.outputs.map)[matrix.os] || matrix.os }}
```

入力 `labels` は振り分けるラベルの一覧です（既定 `["macos-latest"]`）。移せるのは Apple silicon のラベルだけです: `macos-latest`、`macos-14` 以降、それらの `-xlarge`。
