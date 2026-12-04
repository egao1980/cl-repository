# CL Repository

<img src="https://img.shields.io/badge/WARN-LLM%20GENERATED-FF6347"/>

OCI-ориентированная система дистрибуции пакетов Common Lisp.

Языковые версии:
- English: `README.md`
- Russian: `README.ru.md`
- Japanese: `README.ja.md`

Пакеты — это стандартные OCI-артефакты, которые можно публиковать в любой OCI-совместимый registry (GHCR, Docker Hub, Quay и т. д.) и извлекать любым OCI-клиентом (oras, crane, skopeo) или встроенным CL-клиентом.

## Почему CL Repository?

Quicklisp отлично подходит для старта с библиотеками Common Lisp, но у него есть ограничения. Он предоставляет единый курируемый срез, который обновляется раз в месяц — невозможно зафиксировать `cffi` на 0.24.1, пока у коллеги 0.25, и нет lockfile для воспроизводимых сборок. Ещё важнее то, что нет встроенной истории для нативных зависимостей. Если библиотека оборачивает C-библиотеку через CFFI, каждому пользователю нужны корректные headers и toolchain компилятора, чтобы запустить groveler локально. На «чистой» CI-машине эта стоимость настройки быстро растёт.

`cl-repo` идёт другим путём: каждая CL-система упаковывается как OCI-артефакт — тот же формат, что и Docker-образы. Вы публикуете пакет в любой container registry (GHCR, Docker Hub, Harbor в вашей организации) и получаете обратно по точным тегам версий. Registry, который уже используется для контейнеров, одновременно становится вашим Lisp package registry. Никаких дополнительных серверов, новых аккаунтов или собственного протокола.

Ключевая практическая выгода — **platform overlays**. Каждый пакет может включать предсобранные `.so`/`.dylib`/`.dll` и pre-groveled CFFI output для конкретных сочетаний OS/arch (linux/amd64, darwin/arm64 и т. д.). Они собираются один раз в CI и распространяются вместе с исходниками. Когда кто-то выполняет `cl-repo install cffi` на Mac M1, клиент автоматически выбирает подходящий overlay — компилятор C при установке не нужен. Так как CFFI grovel output зависит от OS и архитектуры, но не от реализации CL, одного linux/amd64 overlay достаточно для SBCL, CCL и ECL. Для pure-Lisp систем overlays не нужны вообще — везде работает универсальный source manifest.

Если вы знакомы с qlot, `cl-repo` разделяет ту же проектно-ориентированную философию зависимостей, но заменяет транспортный слой. Там, где qlot тянет из Quicklisp и Ultralisp, `cl-repo` тянет напрямую из OCI registry. Также есть полная совместимость с [OCICL](https://github.com/ocicl/ocicl): пакеты `cl-repo` работают в клиенте OCICL и наоборот. А поскольку это стандартные OCI-артефакты, их всегда можно получить через `oras`, `crane` или `skopeo` вообще без Lisp-инструментов.

**Коротко:**

- Храните пакеты в любом OCI registry, который уже используете (GHCR, Docker Hub, ECR, Harbor, self-hosted)
- Фиксируйте точные версии на проект, с lockfile и digest pinning для воспроизводимого CI
- Platform overlays: предсобранные нативные библиотеки + pre-groveled CFFI под OS/arch — без C-компилятора при установке
- Grovel один раз, используйте везде: один overlay на платформу обслуживает все CL-реализации
- Стандартные OCI-инструменты: pull через `oras`, `crane`, `skopeo` — Lisp не обязателен
- Совместимость с OCICL


**HTTP.** Запросы к реестру идут через `http-protocol` на асинхронном бэкенде cl-stack (`http-backend-async` × `event-backend-libuv`, TLS через `cl-stack-ssl`), если этот стек загружается; иначе — через `http-backend-dexador`. `CL_REPO_HTTP_BACKEND=async|dexador|auto` задаёт выбор явно. В CI-образах dexador остаётся, пока `setup-client` не умеет ставить нативные оверлеи.

**Разрешение зависимостей.** Разрешение начинает с самой новой подходящей версии каждого пакета и подгружает более старые версии только вокруг конфликта. Один sync или install использует общий кэш списков тегов, конфигов, манифестов и токенов. На асинхронном бэкенде запросы к реестру идут до 8 одновременно в одном цикле событий (`CL_REPO_FETCH_JOBS`, 1 — по одному). Конфиги пакетов хранятся между запусками в `$XDG_CACHE_HOME/cl-repository/configs/` (`CL_REPO_CONFIG_CACHE=<каталог>` меняет место, `off` отключает). Запись используется только после того, как HEAD её тега вернул тот же дайджест, под которым она сохранена. `CL_REPO_TRACE_HTTP=1` пишет каждый запрос к реестру в stderr. Пакет, которого нет в lock, sync разрешает до самой новой опубликованной версии, а не до самой новой установленной: более старая копия обновляется, установленная или из собственного дерева клиента (`~/.cl-repository-client`). Новая версия ставится в дерево установки, где проект ищет сначала, и попадает в lock. Пакет из lock сохраняет свою версию, а если ни один реестр недоступен, остаются установленные версии. `(:version name min)`, для которого опубликованы только более старые версии, завершается ошибкой `cl-repo: agent-tools 0.4.1 or later is required; the registry has 0.4.0 (published versions: 0.3.2, 0.4.0)` (условие `unsatisfied-dependencies`), и ничего из старой версии не ставится.

**Без сети.** Повторы — для реестра, который отвечает. Запрос без ответа повторяется (через 1, 2 и 4 с), только если его реестр уже отвечал в этом запуске. Реестр, который ещё не отвечал, получает одну попытку; если она не удалась, cl-repo считает его недоступным: остальные запросы к нему 60 с завершаются сразу (условие `registry-unreachable`, подтип `registry-transport-error`), а в журнале он упоминается один раз. Соединение занимает не больше 10 с (`CL_REPO_CONNECT_TIMEOUT=<секунды>`, `0` — только общий тайм-аут запроса), так что и сеть, которая молча теряет пакеты, даёт ошибку за это время. Без сети sync, у которого все зависимости установлены, после одного неудачного запроса оставляет установленные версии. Sync, которому нужен неустановленный пакет, сразу завершается ошибкой с именем пакета и недоступного реестра. Sync по актуальному `cl-repo.lock`, все записи которого установлены, не отправляет ни одного запроса.

**Перегруженный реестр.** Если реестр отвечает 408, 429, 500, 502, 503 или 504, а также если PUT или POST остался без ответа, запрос отправляется снова до 4 раз (`CL_REPO_REGISTRY_RETRIES=<n>`, `0` — без повторов). Паузы удваиваются от 1 до 30 с со случайной поправкой или следуют `Retry-After` реестра (не больше 120 с). Это касается и публикации: блоб отправляется по своему дайджесту, манифест — по тегу или дайджесту, поэтому повтор безопасен. Ошибки аутентификации и прочие 4xx не повторяются. Когда повторы исчерпаны, ошибка называет запрос, его URL и статус (условие `registry-transient-error`, подтип `registry-error`, с перезапуском `retry`).

## Системы

| Система | Описание |
|--------|----------|
| `cl-oci` | CLOS-библиотека, моделирующая спецификации OCI Image и Distribution |
| `cl-oci-client` | HTTP-клиент OCI Distribution Spec v1.1 |
| `cl-repository-packager` | ASDF-плагин + build matrix для упаковки CL-систем как OCI-артефактов |
| `cl-repository-client` | Клиентская библиотека + CLI для установки пакетов из OCI registry |
| `cl-repository-ql-exporter` | Массовый экспорт из Quicklisp/Ultralisp в OCI-артефакты |

## Быстрый старт

Установите команду `cl-repo`. Нужны [Roswell](https://roswell.github.io/) с SBCL, [`oras`](https://oras.land/docs/installation) и python3:

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash
```

Клиент ставится в `~/.cl-repository-client`, команда — в `~/.local/bin/cl-repo`. Для обновления запустите скрипт ещё раз. `~/.cl-repository-client` — символическая ссылка на каталог релиза в `~/.cl-repository-client.releases/`. Обновление собирает новый клиент в новом каталоге релиза, проверяет его через `cl-repo --version` и только потом одним переименованием направляет ссылку на него. Каждый `cl-repo` работает из того каталога релиза, с которым запустился, поэтому команда, запущенная во время обновления, сохраняет свой клиент, а неудачное обновление оставляет старый. Предыдущий релиз остаётся; более старые удаляются, когда не менялись час.

В каталоге проекта:

```sh
cl-repo sync
cl-repo test
cl-repo publish
```

Обычного `.asd` достаточно. `qlfile` и `qlfile.lock` в том же каталоге ставятся вместе с ним, каждая запись со своими зависимостями; каталог с одним только `qlfile` — тоже проект.
Реестр по умолчанию — `https://ghcr.io` / `egao1980/cl-systems`.
`cl-repo test` запускает тесты в свежем образе того же SBCL, которому передаётся только source registry, поэтому собственные системы клиента (dexador, cl+ssl и его OpenSSL) там не загружены. `CL_REPO_TEST_IN_PROCESS=1` запускает их в образе клиента. При этом компиляция зависимостей проекта не печатает заметки компилятора, style-warning и строки `; compiling file`; настоящие предупреждения зависимостей печатаются, а собственные файлы проекта печатают всё. `CL_REPO_VERBOSE=1` печатает и заметки зависимостей.

Тестовый образ считается успешным, только если он завершился с кодом 0 и записал маркер завершения после возврата `asdf:test-system`. Образ, который завершился с кодом 0 посреди тестов, даёт ошибку «the test image exited before the test-op finished». Action `ci` проверяет то же самое в фазе test, которая на CCL, ECL и ABCL идёт в том же процессе. Команда `cl-repo` тоже это проверяет, когда тесты идут в её собственном процессе (`CL_REPO_TEST_IN_PROCESS=1`): она даёт `cl-repo test` новый файл-маркер и считает ошибкой код 0, если маркер не дописан.
Каждый образ, который запускает cl-repo (клиент, тестовый образ, Lisp из `cl-repo run`), компилирует в один каталог fasl, `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. В SBCL каждая компиляция там держит эксклюзивную блокировку своего fasl (`<fasl>.lock` рядом с ним), а каждая загрузка — разделяемую, так что параллельные запуски не удаляют fasl друг друга посреди загрузки.
Команда `cl-repo` запускает SBCL с кучей 4096 MB, как `sbcl-dynamic-space-mb` в CI (SBCL на macOS по умолчанию берёт 1 GB, и холодная компиляция большого набора тестов может её исчерпать). Тестовый образ получает тот же размер. `CL_REPO_DYNAMIC_SPACE_MB=<MB>` задаёт другой размер; пустое значение или `0` оставляет его Roswell и SBCL.
Сборка клиента ничего не печатает в stdout, где только вывод команды: `V=$(cl-repo --version)` получает строку версии и при первом запуске после обновления, который компилирует клиент. Вывод компилятора не показывается. `CL_REPO_VERBOSE=1` направляет его в stderr, а неудачная сборка выводит его в stderr перед ошибкой. Предупреждения самого cl-repo и библиотеки во время её загрузки по-прежнему идут в stderr.

`cl-repo sync` (а значит, и `test`, и `run`) записывает замыкание зависимостей проекта в `cl-repo.lock`: для каждого пакета версию, index digest и реестр — ровно те версии, которые затем загружает реестр проекта. Пока lock актуален (содержимое `.asd` верхнего уровня, `qlfile`, `qlfile.lock` и `cl-repo.conf` проекта то же, что при его записи, и он фиксирует всё, до чего доходит обход зависимостей), sync ставит из него: без разрешения зависимостей и без списков тегов, а скачивается только отсутствующая локально версия, после проверки digest. Иначе sync разрешает зависимости и перезаписывает lock. `--locked` вместо разрешения завершается ошибкой, если lock не актуален. `--no-lock` разрешает, не читая и не записывая lock. `cl-repo restore` заново ставит все записи lock. Время изменения файлов не учитывается (свежий checkout даёт всем файлам новое): lock записывает sha256 каждого из этих файлов (CRLF читается как LF) второй формой после записей, `(:inputs (("name" "sha256:…") …))`; старые клиенты читают только первую форму, поэтому такой lock они по-прежнему читают. Lock без этой записи (его написал старый клиент) актуален, если проходят остальные проверки, и sync, ставящий из него, добавляет запись, не меняя записи пакетов; `--locked` файл не трогает. Запись без реестра и без digest (локальная установка), которая не установлена, делает lock неактуальным, и `--locked` на ней завершается ошибкой. Запись, версия которой не является тегом (пакет без `:version` ставится как `latest`), скачивается по digest. Lock, в котором смешаны линии пакетов, тоже не актуален: старый многосистемный образ (`sql-backend-postgres:0.1.0` содержит `sql-protocol.asd` 0.1.0) рядом с более новым собственным пакетом того, что он содержит (`sql-protocol` 0.2.0). Sync заново разрешает такой образ до новейшей опубликованной версии и завершается ошибкой (condition `mixed-package-lines`), если набор всё ещё смешан. `latest` — подвижный тег: если он указывает на другой digest, чем записан в lock, скачивается записанный digest, пока реестр его отдаёт; если нет, lock не актуален и sync разрешает заново (`--locked` завершается ошибкой). Релизный тег с другим digest по-прежнему даёт ошибку (`lockfile-digest-mismatch`).

### CLI

```sh
cl-repo sync
cl-repo test
cl-repo run -- sbcl --script tool.lisp
cl-repo ros --system foo/tool -l tool.lisp -q
cl-repo publish
cl-repo add-overlay
cl-repo version --bump patch
cl-repo publish --overlay
cl-repo install alexandria
cl-repo prune
```


### Запуск Lisp

`cl-repo run -- <команда…>` делает sync и запускает команду. Lisp (ros, sbcl, ccl, ecl, abcl) стартует с уже настроенным source registry; `CL_SOURCE_REGISTRY` не экспортируется (файлы конфигурации source-registry не читаются; записи `:tree` / `:directory` из переданного `CL_SOURCE_REGISTRY` используются одинаково в sync, test и run). `cl-repo ros …` — краткая форма `cl-repo run -- ros …` (то же для остальных Lisp). Ведущие `--system NAME` / `--overlay NAME` относятся к cl-repo; всё остальное уходит в Lisp без изменений, включая `--help` и `ros run`. `cl-repo ros` запускает Roswell с `+Q`, без Quicklisp: система, которой нет в реестре проекта, не загружается, а не приходит из дистрибутива Quicklisp в Roswell. `-Q` среди аргументов снова включает Quicklisp.

### Версии

`cl-repo version` печатает `:version`, `cl-repo version 1.4.0` задаёт, `cl-repo version --bump major|minor|patch|revision` повышает (`revision` — четвёртая часть поверх upstream-релиза: `3.5.9` → `3.5.9.1`). Меняется только строка версии в `.asd`; `--system foo/bar` выбирает другой `defsystem`. Workflow публикации делает `cl-repo version "$V"` — без `sed` и скриптов синхронизации.

`cl-repo --version` (или `-V`) печатает сам клиент: релиз, из которого установлен его каталог, и каталог, `cl-repo 0.27.38 (/home/me/.cl-repository-client/cl-oci-0.27.38/)`. Клиент, запущенный из checkout, печатает `unknown version`.

### Онбординг существующих проектов

```sh
cl-repo sync
cl-repo test
```

### Встроенный OCI-конфиг в `.asd`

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

Полная спецификация: [docs/spec.md](docs/spec.md).

### Инкрементальные platform overlays

Platform overlays аддитивны. Можно сначала опубликовать pure-Lisp пакет, а затем добавить platform-specific overlays (например, из CI job на разных OS/arch runner).

#### Workflow

1. **Опубликуйте пакет только с исходниками** (universal manifest, без overlays):

```lisp
(defsystem "my-cffi-lib"
  :version "1.0.0"
  :depends-on ("cffi")
  :components (...))
```

```sh
cl-repo publish my-cffi-lib --registry ghcr.io --namespace my-org/my-project
```

2. **Соберите нативные библиотеки** на каждой целевой платформе (в CI или локально).

3. **Запишите overlay в `.asd`**, затем опубликуйте. `add-overlay` только правит файл, и только значение `:overlays` этой системы: комментарии, `#+` и вёрстка сохраняются. Вызов без флагов — os и arch этой машины. Любой из `--os`, `--arch`, `--lisp` оставляет только указанные части (флаг без значения — эта машина). Файлы кладите в `lib/<key>/`, grovel — в `grovel/<key>/`.

```sh
cl-repo add-overlay --os linux --arch amd64
cl-repo add-overlay --lisp ecl
cl-repo publish
cl-repo publish --overlay
```

`publish` пушит исходный манифест и каждый overlay, чьи файлы есть. `publish --overlay` пропускает исходники и пушит самое специфичное совпадение для этой машины. `publish --overlay cuda` пушит именованный overlay. `sync` ставит все подходящие безымянные overlay, от общего к частному. Имя вроде `cuda` не ставится, пока не вызван `cl-repo sync --overlay cuda`.

#### CI потребителя (canned actions)

Не копируйте `ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp`. Метаданные пакета и CI — в `.asd` (`:depends-on` + `:properties (:cl-repo …)`). Хуки в `scripts/ci/` только если canned-пути недостаточно.

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

Приватные зависимости на `ghcr.io`: см. [Приватные пакеты](#приватные-пакеты).

Ubuntu-джобы в `test-system.yml` / `publish-source.yml` идут в
`ghcr.io/egao1980/cl-repository/ci-base` (Roswell + SBCL + клиент уже стоят).
Это `jobs.<id>.container`, не Docker container action.
macOS / Windows job container не поддерживают — ставят тулчейн на VM (с кэшем). Образ пересобирается после каждого релиза клиента с этой версией внутри и тегом `client-<version>` (теги и локальная сборка — [docker/ci-base](docker/ci-base/README.md)).

macOS-задачи репозиториев egao1980 сначала идут на self-hosted Mac и на hosted macOS только когда его нет (#253). Небольшая Linux-задача `route` читает heartbeat Mac и отображает `macos-latest` на self-hosted метки (`[self-hosted, macOS, ARM64, cl-fallback]`) или оставляет как есть. Pull request из форка всегда получает hosted macOS. Переменная репозитория `SELF_HOSTED_MACOS=false` — только hosted; `SELF_HOSTED_MACOS=true` включает это для репозитория другого владельца. Workflow со своими macOS-задачами используют то же правило через [`.github/actions/macos-runner`](.github/actions/macos-runner/action.yml):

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

Другие реализации (ECL / CCL / ABCL) — через `test-system-impl.yml`: те же
фазы install/test на VM, реализацию ставит и кэширует Roswell. ECL по умолчанию
`26.5.5` (пин cl-stack-mobile):

```yaml
jobs:
  test-ecl:
    uses: egao1980/cl-repository/.github/workflows/test-system-impl.yml@main
    with:
      lisp: ecl            # или ccl-bin / abcl-bin (JNA для CFFI подключён)
```

Или по шагам:

```yaml
permissions:
  contents: read
  packages: read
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

Source-only publish: `publish-source.yml`. Native: `publish-native-package.yml`. Подробности: [`.github/actions/ci`](.github/actions/ci/).

`setup-lisp` кладёт клиент на runner и не экспортирует `CL_SOURCE_REGISTRY`. На голой VM вызывает `setup-client` + `setup-roswell` и кэширует `~/.roswell` и `.cl-repository` (ключ клиента — резолвленный semver, не алиас `:latest`). `setup-client` резолвит `ghcr.io/egao1980/cl-repository/cl-repository-client:latest` (system-name **anchor**) → semver из аннотации → `oras pull`. **Не пиньте git-тег этого репозитория как версию Lisp-клиента** — `version` только чтобы заморозить OCI-артефакт. Вызывайте `setup-lisp` в **каждом job**, которому нужен клиент. Дальше job вызывает `cl-repo sync` и `cl-repo test`.

#### Пример CI (GitHub Actions)

```yaml
jobs:
  publish-source:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
      - run: cl-repo publish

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
```

Клиент автоматически выберет подходящий overlay при установке — pure-Lisp системы overlays полностью пропускают.

### Установка

```sh
cl-repo install alexandria
cl-repo install cffi:0.24.1
```

Артефакты — обычные OCI-образы. `oras`, `crane` и `skopeo` умеют их скачивать. В ASDF их ставит `cl-repo install`.

### Удаление старых версий

`cl-repo install` и `sync` создают по каталогу на версию в `~/.local/share/cl-repository/systems/NAME/VERSION/` (`$XDG_DATA_HOME/cl-repository/systems/`, если `XDG_DATA_HOME` задана) и никогда их не удаляют. Sync сравнивает каждое установленное дерево замыкания с образом, который реестр отдаёт для его тега (или с дайджестом из `cl-repo.lock`), и скачивает устаревшее заново. `cl-repo prune` показывает версии, которые больше ничему не нужны, и сколько места они занимают; `cl-repo prune --delete` удаляет их.

```sh
cl-repo prune                         # только показать
cl-repo prune --lock ../other-project # оставить и то, что в lock того проекта
cl-repo prune --delete
```

Остаются: самая новая версия каждой системы (её загружает ASDF), последняя установленная версия, каждая версия из `cl-repo.lock`, `qlfile.lock` или `qlfile` в текущем каталоге и в каждом `--lock <файл или каталог проекта>`, и версии, из которых состоит работающий клиент. У проекта, где запускали sync, версии записаны в его `cl-repo.lock`; проекты в других местах передайте через `--lock`. Вместе с удалёнными версиями уходят provides-ссылки (`systems/X -> systems/NAME/`), нужные только им, их записи в кэше digest и их fasl в `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. `--dry-run` вместе с `--delete` только показывает. `cl-repo gc` — та же команда. Релизы самого клиента (`~/.cl-repository-client.releases/`) не затрагиваются: старые удаляет `install.sh`.

### Приватные пакеты

`cl-repo` скачивает анонимно, пока не найдёт учётные данные для хоста реестра. Побеждает первый подходящий источник:

| Источник | Куда отправляется | Имя пользователя |
|---|---|---|
| `CL_REPO_REGISTRY_TOKEN` | хосты из `CL_REPO_REGISTRY_HOST` (через запятую, по умолчанию `ghcr.io`) | `CL_REPO_REGISTRY_USERNAME`, по умолчанию `x-access-token` |
| `GITHUB_TOKEN` вместе с `GITHUB_ACTOR` (GitHub Actions задаёт оба) | только `ghcr.io` | `GITHUB_ACTOR` |
| `auths` в `config.json` Docker (`$DOCKER_CONFIG`, иначе `~/.docker`), в том виде, в каком его пишет `docker login` | хост этой записи | из записи |

Пустая переменная считается незаданной. Credential helpers (`credsStore`, `credHelpers`) не читаются: вместо них задайте `CL_REPO_REGISTRY_TOKEN`. Учётные данные уходят на token endpoint реестра (или в сам реестр, если он просит Basic auth), ни на какой другой хост, и никогда не печатаются. Если реестр их отвергает, `cl-repo` останавливается с ошибкой, в которой названа переменная или файл, но не значение. Анонимного запроса вместо этого нет: он выдал бы приватный пакет за отсутствующий. Чтобы скачивать анонимно, уберите переменную. Публикация эти учётные данные не использует.

Локально, через GitHub CLI (токену нужен `read:packages`):

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

В CI (`test-system.yml`, `test-system-impl.yml`, action `ci`) из `ghcr.io` скачивает `GITHUB_TOKEN` джобы (`permissions: packages: read`). Он читает публичные пакеты, а приватный пакет — после того как пакет даст доступ вызывающему репозиторию. На странице пакета откройте **Package settings → Manage Actions access → Add repository** и выберите роль *Read*. Если пакет не может дать доступ (им владеет другой аккаунт), сохраните personal access token с `read:packages` как секрет и передайте его как `registry-token`. Workflow кладёт его в `CL_REPO_REGISTRY_TOKEN`, который идёт раньше `GITHUB_TOKEN`:

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    secrets:
      registry-token: ${{ secrets.PACKAGES_READ_TOKEN }}
```

В собственных шагах задайте `CL_REPO_REGISTRY_TOKEN` в `env:`.

### Загрузка пакетов OCICL

`cl-repo` умеет тянуть пакеты из [OCICL](https://github.com/ocicl/ocicl) registry (`ghcr.io/ocicl/*`). Зарегистрируйте namespace OCICL с `:type :ocicl`:

```lisp
(asdf:load-system "cl-repository-client")
(cl-repo:add-registry "https://ghcr.io" :namespace "ocicl" :type :ocicl)
(cl-repo:load-system "alexandria")
```

Можно смешивать `cl-repo` и OCICL registry — клиент ищет по порядку:

```lisp
(cl-repo:add-registry "https://ghcr.io" :namespace "my-org/my-project")          ; формат cl-repo (дефолт для GitHub)
(cl-repo:add-registry "https://ghcr.io" :namespace "ocicl" :type :ocicl)          ; формат OCICL
(cl-repo:load-system "alexandria")  ; сначала cl-repo, затем fallback на OCICL
```

Различия OCICL обрабатываются автоматически: empty config blobs, stripping tarball prefix, date-commit version tags.

Пакеты `cl-repo` также OCICL-совместимы — source layer использует корневой префикс `<name>-<version>/` и соответствующий layer title (`<name>-<version>.tar.gz`), поэтому клиент OCICL может потреблять пакеты `cl-repo` напрямую.

### Защита систем от обновления

При работе внутри живого Lisp-образа (например, подключённого через Swank/SLIME или Slynk/SLY) обновление определённых систем может разорвать активные соединения. `cl-repository-client` предоставляет два механизма защиты, включённых по умолчанию:

**1. Защита по префиксу** -- системы, совпадающие с `*protected-system-prefixes*` (по умолчанию: `("swank" "slynk")`), пропускаются, если соответствующий пакет присутствует в образе. Покрывает основную систему и все подсистемы (например, `swank/sbcl`, `slynk/mrepl`).

**2. Снапшот загруженных систем** -- при первом использовании `load-system` или `update` фиксируется снимок всех зарегистрированных ASDF-систем. Эти системы никогда не обновляются и не переустанавливаются. Управляется переменной `*protect-loaded-systems*` (по умолчанию: `T`).

```lisp
;; Programmatic API
(setf cl-repo:*protected-system-prefixes* '("swank" "slynk" "my-server"))
(setf cl-repo:*protect-loaded-systems* t)     ; по умолчанию
(cl-repo:snapshot-loaded-systems)              ; явный снапшот (обычно автоматический)
```

CLI: используйте `--protect` (повторяемая опция) для добавления дополнительных префиксов:

```sh
cl-repo update --protect hunchentoot --protect my-app
cl-repo load alexandria --protect swank
```

Используйте `--force` для обхода всей защиты и принудительного обновления.

## Примеры

| Пример | Описание |
|---------|----------|
| [01-basic-usage](examples/01-basic-usage/) | Загрузка систем из REPL и CLI |
| [02-publish-system](examples/02-publish-system/) | Сборка и публикация CL-системы |
| [03-quicklisp-mirror](examples/03-quicklisp-mirror/) | Зеркалирование Quicklisp в OCI |
| [04-native-deps](examples/04-native-deps/) | CFFI + platform overlays |
| [05-ci-workflow](examples/05-ci-workflow/) | CI/CD на GitHub Actions |
| [06-asd-embedded-config](examples/06-asd-embedded-config/) | OCI-конфиг, встроенный в `.asd` |
| [07-multiplatform-native-ci](examples/07-multiplatform-native-ci/) | Реальная C-библиотека + CFFI grovel + мультиплатформенный CI |
| [08-github-qlot-onboarding](examples/08-github-qlot-onboarding/) | Онбординг GitHub и qlot проектов в OCI |

## Разработка

Нужны [Roswell](https://github.com/roswell/roswell) и [qlot](https://github.com/fukamachi/qlot).

```sh
qlot install
qlot exec ros run
```

Также можно использовать devcontainer (VS Code / Cursor с Roswell + Alive).

### Запуск тестов

Unit-тесты:

```sh
qlot exec ros -e '(asdf:test-system "cl-oci")'
qlot exec ros -e '(asdf:test-system "cl-oci-client")'
qlot exec ros -e '(asdf:test-system "cl-repository-packager")'
qlot exec ros -e '(asdf:test-system "cl-repository-client")'
qlot exec ros -e '(asdf:test-system "cl-repository-ql-exporter")'
```

Integration-тесты (нужен Docker OCI registry на `localhost:5050`):

```sh
docker run -d -p 5050:5000 --name oci-registry registry:2
qlot exec ros -e '(asdf:test-system "cl-repository-integration-tests")'
```

Локальное тестирование GitHub Actions через Docker + `act`:

```sh
act -W .github/workflows/test.yml -P ubuntu-latest=ghcr.io/catthehacker/ubuntu:act-latest
```

Полный туториал: [docs/tutorial-local-testing-docker-act.md](docs/tutorial-local-testing-docker-act.md).

## Лицензия

MIT
