# CI с cl-repo

Языковые версии: English (`ci.md`), Russian (`ci.ru.md`), Japanese (`ci.ja.md`).

Workflow и actions GitHub Actions из этого репозитория для проектов, которые ставят, тестируют и публикуют через `cl-repo`. Сам клиент описан в [reference.ru.md](reference.ru.md).

## Готовые workflow

Не копируйте `ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp`. Метаданные пакета и CI — в `.asd` (`:depends-on` + `:properties (:cl-repo …)`). Хуки в `scripts/ci/` только если готового пути недостаточно.

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

| Workflow | Назначение |
|---|---|
| `test-system.yml` | `cl-repo sync`, затем `cl-repo test`, на SBCL |
| `test-system-impl.yml` | То же на ECL, CCL или ABCL |
| `publish-source.yml` | Публикация пакета только с исходниками |
| `publish-native-package.yml` | Публикация пакета с нативными overlays ([ci-native-publish.ru.md](ci-native-publish.ru.md)) |

Ubuntu-джобы в `test-system.yml` / `publish-source.yml` идут в
`ghcr.io/egao1980/cl-repository/ci-base` (Roswell + SBCL + клиент уже стоят).
Это `jobs.<id>.container`, не Docker container action. Образ пересобирается после
каждого релиза клиента с этой версией внутри и тегом `client-<version>` (теги и
локальная сборка — [docker/ci-base](../docker/ci-base/README.md)).
macOS / Windows job container не поддерживают — ставят тулчейн на VM (с кэшем).

**Клиент собран заранее.** На VM (macOS, Windows, Ubuntu без `ci-image`) `setup-lisp` тянет собранный клиент `cl-repo-bin:<version>-<os>-<arch>`: клиент, его bootstrap-зависимости и их fasl одним pull, с кэшем по digest. Дерево исходников тянут только jobs самого cl-repository, которые собирают клиент (`prebuilt: "false"`). Другие Lisp получают то же дерево и компилируют клиент один раз. Подробнее: [Клиент через oras](reference.ru.md#клиент-через-oras).

**Кэш зависимостей.** `test-system.yml` и `test-system-impl.yml` кэшируют установленные системы вместе с fasl ([dep-cache](../.github/actions/dep-cache/README.md)). Job без точного совпадения ключа восстанавливает самый новый кэш той же ОС, архитектуры, версии Lisp и образа ci-base: того же дня, более раннего дня или более ранней версии клиента. Из кэша, созданного в другом домашнем каталоге, берутся только системы, они компилируются заново (#606). Собственные fasl проекта не кэшируются: каждый запуск компилирует системы проекта и его тестовые системы из checkout (#461).

## Покрытие

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    with:
      coverage: "true"      # сводка в логе, артефакт coverage-<os>
      coverage-min: "80"    # по желанию: ошибка, если покрытие выражений меньше 80%
```

Шаг тестов вызывает `cl-repo test --coverage` (SBCL 2.6+, клиент 0.28.0+). Каждая ОС печатает сводку покрытия и выгружает `coverage/lcov.info` и `coverage/html/` как артефакт `coverage-<os>` (Linux, macOS, Windows). `coverage-min` сам по себе включает покрытие. Свой job передаёт `coverage` / `coverage-min` в фазу test action `ci`. Подробности: [reference.ru.md](reference.ru.md#покрытие).

## Записи lock из дерева клиента

`cl-repo.lock` фиксирует пакеты, которые проект загружает из собственного дерева клиента, с `:client-tree t`, в версии того клиента, что записал lock. Клиент в CI следует за `latest`, поэтому lock с машины разработчика часто называет другую версию, чем у клиента на раннере. В CI готовые workflow и action `ci` тогда берут копию раннера (`CL_REPO_CLIENT_TREE=accept`): job не падает и не ставит зафиксированную версию, а `cl-repo.lock` в checkout не переписывается. Локальный `cl-repo sync` по умолчанию по-прежнему останавливается с `client-tree-version-mismatch`. Если копия раннера ниже границы `:version` какой-либо из зависимостей, ставится зафиксированная версия ([#620](https://github.com/egao1980/cl-repository/issues/620)).

Чтобы это изменить, передайте `client-tree: install` (поставить зафиксированную версию) или `client-tree: error` в `test-system.yml`, `test-system-impl.yml`, `publish-source.yml` или action `ci`. Свой job может задать `CL_REPO_CLIENT_TREE` в `env:`; вход action важнее. Подробности: [reference.ru.md](reference.ru.md#пакеты-из-собственного-дерева-клиента).

## Версии, которые уже есть в реестре

`publish-source.yml` и фаза publish action `ci` не трогают версию, которая уже есть в реестре: в логе `already on the registry: not publishing it again`, job проходит. Пересборка не совпадает побайтно, и повторный push сменил бы digest, который записали клиенты. Поэтому репозиторий с несколькими системами может публиковать все системы на каждом релизе: уходят только те, у которых поднята версия. `force: true` публикует заново намеренно (например, после исправления packager).

## Другие реализации

Другие реализации (ECL / CCL / ABCL) — через `test-system-impl.yml`: те же
фазы install/test на VM, реализацию ставит и кэширует Roswell. ECL по умолчанию
`26.5.5` (пин cl-stack-mobile):

```yaml
jobs:
  test-ecl:
    uses: egao1980/cl-repository/.github/workflows/test-system-impl.yml@main
    with:
      lisp: ecl            # или ccl-bin / abcl-bin (JNA для CFFI подключён)
      uv: "true"           # по желанию: uv в PATH
      env: |               # по желанию: строки NAME=VALUE для install и test
        UV_PYTHON_PREFERENCE=only-managed
```

Входы `uv`, `coursier`, `maven` и `env` те же, что у `test-system.yml`, с теми же значениями по умолчанию; плюс `working-directory` для проекта в подкаталоге. Матрицы ОС нет: один job на вызов, на `runs-on` (по умолчанию `ubuntu-latest`). macOS не направляется на self-hosted Mac сам: передайте его метку (`cl-fallback`) в `runs-on`.

Где работает:

| `lisp:` | `ubuntu-latest` | self-hosted macOS | `macos-latest` | `windows-latest` |
|---|---|---|---|---|
| `ecl` | Да, используется в CI. Зависимости сборки из apt; ECL собирается из исходников один раз (~6 мин), кэшируется | Только если ECL там уже установлен | Не проверено: нет шага с зависимостями сборки | Не проверено: Roswell собирает ECL через configure/make |
| `ccl-bin` | Да, используется в CI | Только если CCL там уже установлен | Не проверено | Не проверено |
| `abcl-bin` | Да, используется в CI. JDK 21, jar-файлы JNA кэшируются | Только если ABCL там уже установлен | Не проверено | Не проверено: `CLASSPATH` для JNA собирается через `:`, а Windows нужен `;` |

На self-hosted раннере workflow никогда не ставит Lisp: его `~/.roswell` общий с другими job (#314). Он запускает установленный через `ros -L`.

## Свой job по шагам

```yaml
permissions:
  contents: read
  packages: read
# Только Ubuntu — на macos/windows уберите container:.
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

Подробности: [`.github/actions/ci`](../.github/actions/ci/). Фаза test успешна, только если тесты записали маркер завершения (`CL_REPO_CI_TEST_MARKER`); на CCL, ECL и ABCL тесты идут в процессе клиента, и код 0 посреди тестов всё равно даёт ошибку.

`setup-lisp` кладёт клиент на runner и не экспортирует `CL_SOURCE_REGISTRY`. На голой VM вызывает `setup-client` + `setup-roswell` и кэширует `~/.roswell` и `.cl-repository` (ключ клиента — резолвленный semver, не алиас `:latest`). `setup-client` резолвит `ghcr.io/egao1980/cl-repository/cl-repository-client:latest` (system-name **anchor**) → semver из аннотации → `oras pull`. **Не пиньте git-тег этого репозитория как версию Lisp-клиента** — `version` только чтобы заморозить OCI-артефакт. Вызывайте `setup-lisp` в **каждом job**, которому нужен клиент (диски runner'ов не общие). Дальше job вызывает `cl-repo sync` и `cl-repo test`.

### Публикация из матрицы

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

Клиент автоматически выберет подходящий overlay при установке — pure-Lisp системы overlays полностью пропускают. Для схемы «параллельная матрица → артефакты → одна публикация» (как в grpc / cl-stack-ssl) вызывайте `egao1980/cl-repository/.github/workflows/publish-native-package.yml@main`: caller собирает артефакты `native-<os>-<arch>`, а переиспользуемый job раскладывает исходники Lisp, упаковывает overlays и пушит в `ghcr.io/<owner>/cl-systems/<package>:<version>`. См. [ci-native-publish.ru.md](ci-native-publish.ru.md).

## Приватные пакеты в CI

В CI (`test-system.yml`, `test-system-impl.yml`, action `ci`) из `ghcr.io` скачивает `GITHUB_TOKEN` джобы (`permissions: packages: read`). Он читает публичные пакеты, а приватный пакет — после того как пакет даст доступ вызывающему репозиторию. На странице пакета откройте **Package settings → Manage Actions access → Add repository** и выберите роль *Read*. Если пакет не может дать доступ (им владеет другой аккаунт), сохраните personal access token с `read:packages` как секрет и передайте его как `registry-token`. Workflow кладёт его в `CL_REPO_REGISTRY_TOKEN`, который идёт раньше `GITHUB_TOKEN`:

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    secrets:
      registry-token: ${{ secrets.PACKAGES_READ_TOKEN }}
```

В собственных шагах задайте `CL_REPO_REGISTRY_TOKEN` в `env:`. Порядок источников учётных данных — в [reference.ru.md](reference.ru.md#приватные-пакеты).

Сами тесты токенов не получают: `cl-repo test` читает их для своего sync и запускает тестовый образ без `GITHUB_TOKEN` и `CL_REPO_REGISTRY_TOKEN` (#602). Тестам, которые скачивают приватные пакеты, нужен `test-token: "true"` (`test-system.yml`, `test-system-impl.yml`, action `ci`).

## macOS: сначала self-hosted

macOS-задачи репозиториев egao1980 сначала идут на self-hosted Mac и на hosted macOS только когда его нет (#253). Небольшая Linux-задача `route` читает heartbeat Mac и отображает `macos-latest` на self-hosted метки (`[self-hosted, macOS, ARM64, cl-fallback]`) или оставляет как есть. Диспетчер на Mac, который запускает по runner'у на задачу, обновляет heartbeat каждые 60 с, пока может достучаться до GitHub; heartbeat старше 10 минут (вход `max-age-minutes`), отсутствующий или нечитаемый отправляет задачи на hosted macOS. Pull request из форка всегда получает hosted macOS. Переменная репозитория `SELF_HOSTED_MACOS=false` — только hosted; `SELF_HOSTED_MACOS=true` включает это для репозитория другого владельца. `test-system.yml` делает это сам. Workflow со своими macOS-задачами используют то же правило через [`.github/actions/macos-runner`](../.github/actions/macos-runner/action.yml):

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

Вход `labels` перечисляет метки для маршрутизации (по умолчанию `["macos-latest"]`). Переносятся только метки Apple silicon: `macos-latest`, `macos-14` и новее и их размеры `-xlarge`.
