# CL Repository

<img src="https://img.shields.io/badge/WARN-LLM%20GENERATED-FF6347"/>

Пакеты Common Lisp в виде OCI-образов и инструмент для проектов (`cl-repo`), который их ставит, фиксирует в lock, тестирует и публикует.

Языковые версии:
- English: `README.md`
- Russian: `README.ru.md`
- Japanese: `README.ja.md`

- **Любой OCI registry подходит для Lisp.** Пакеты — обычные OCI-артефакты на GHCR, Docker Hub, Quay, Harbor или вашем собственном реестре. `oras`, `crane` и `skopeo` скачивают их вообще без Lisp. Реестр по умолчанию — `ghcr.io/egao1980/cl-systems`.
- **Файл проекта — обычный `.asd`.** `cl-repo sync` ставит то, что названо в `:depends-on` (и в `qlfile`, если он есть). Дополнительные данные для упаковки лежат в `.asd` в `:properties (:cl-repo …)`.
- **Воспроизводимая установка.** `cl-repo.lock` фиксирует версию, digest и реестр каждого пакета. Sync по актуальному lock ничего не разрешает заново.
- **Тесты в чистом образе.** `cl-repo test` запускает `asdf:test-system` в свежем SBCL, который видит только source registry проекта.
- **Нативные библиотеки без компилятора C.** Platform overlays содержат готовые `.so` / `.dylib` / `.dll` и результат grovel для каждой пары OS и arch.
- **Совместимость с OCICL.** cl-repo читает пакеты OCICL, а OCICL читает пакеты cl-repo.

## Установка

Нужны [Roswell](https://roswell.github.io/) с SBCL, [`oras`](https://oras.land/docs/installation) и python3.

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash
```

Клиент ставится в `~/.cl-repository-client`, команда — в `~/.local/bin/cl-repo`. Для обновления запустите ту же строку ещё раз: новый релиз собирается и проверяется рядом со старым, а при неудаче остаётся старый. `cl-repo --version` печатает установленный релиз.

**Сохранённый образ.** Если Lisp по умолчанию в Roswell — SBCL, `cl-repo` запускает сохранённый исполняемый файл с уже загруженным клиентом, а не загружает клиент в каждом процессе: `cl-repo --version` занимает около 0,2 с вместо 0,9 с на macOS arm64. Его собирает проверка при установке. Он лежит в `~/.cache/common-lisp/cl-repo/images/<client>/<lisp>/cl-repo`; корень задаёт `CL_REPO_IMAGE_DIR`. Образ собирается заново, когда меняется каталог клиента, Lisp, ОС или `CL_REPOSITORY_DEST`, а также когда исходник клиента (`src/`, `roswell/`, `*.asd`) новее образа, так что исправленный checkout получает новый образ при следующем запуске. Если из дерева клиента пропал пакет, образ сначала пробно запускается. Неудачная сборка загружает клиент как раньше и записывает `<image>.failed`; сборка повторяется через час или когда меняется исходник клиента, а сразу — если удалить этот файл. `CL_REPO_IMAGE=0` загружает клиент как раньше.

**С `ros install`.** `ros install <client>/roswell/cl-repo.ros` кладёт копию скрипта в `~/.roswell/bin`, на Windows вместе с `cl-repo.cmd`, командой для PowerShell и cmd.exe. Roswell запускает эту копию без лаунчера, поэтому образ запускает сам скрипт: первый запуск собирает `cl-repo-ros` (`cl-repo-ros.exe`) в том же каталоге по тем же правилам, следующие запускают его. Файлы, которые поставляются рядом со скриптом, копия берёт из `roswell/` клиента.

**Другие способы установки.** Клиент — публичный OCI-образ, поэтому `oras` может скачать его без `install.sh`, а Lisp может загрузить его как обычную систему ASDF. Он работает и на других Lisp, кроме SBCL. См. [Клиент через oras](docs/reference.ru.md#клиент-через-oras) и [Другие Lisp: CCL](docs/reference.ru.md#другие-lisp-ccl).

## Первые шаги

Новый проект:

```sh
cl-repo init my-lib                  # ./my-lib/: .asd, тесты Rove, workflow для CI и публикации
cd my-lib && cl-repo test            # проходит сразу после создания
cl-repo bundle                       # исполняемый файл с нативными библиотеками в dist/<name>/ (нужен :entry-point)
cl-repo bundle --target emscripten/wasm32 --miser <dir>   # мир Miser и его VM для web worker
```

`--template protocol` создаёт CLOS-протокол с бэкендом в памяти, `--template app` — программу командной строки. Подробности: [docs/reference.ru.md](docs/reference.ru.md#новые-проекты).

В каталоге с `.asd`:

```sh
cl-repo sync                         # поставить зависимости и записать cl-repo.lock
cl-repo sync --target emscripten/wasm32 --export deps/   # зависимости для другой платформы и копия исходников
cl-repo test                         # sync, затем test-op в свежем образе
cl-repo ros -e '(asdf:load-system "my-lib")' -q   # sync, затем Lisp с проектом
cl-repo info alexandria              # что есть в реестре для пакета
cl-repo install cffi:0.24.1          # поставить пакет по имени и версии вместе с зависимостями
```

Если в каталоге несколько `.asd`, назовите систему: `cl-repo test my-lib`. `cl-repo --help` показывает все команды.

## Основные понятия

### Реестр и якоря `latest`

Пакет `foo` версии `1.2.0` — это образ `<registry>/<namespace>/foo:1.2.0`. У каждого имени системы есть ещё маленький якорь `foo:latest`, который указывает на релиз. Голое имя, `foo:latest` и `"latest"` в зависимости идут по этому якорю; `cl-repo info foo:latest` показывает якорь, а затем релиз. Разрешение начинает с самой новой подходящей версии и смотрит на более старые только вокруг конфликта.

### `.asd` и метаданные `:cl-repo`

`.asd` читается как данные: `:version`, `:depends-on` и `:properties`. Форма `#.` в нём пропускается и никогда не вычисляется. Дополнительные данные для упаковки (нативные библиотеки, overlays, настройки CI) лежат в `:cl-repo`:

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

`cl-repo version` печатает или задаёт `:version`; `cl-repo version --bump patch` повышает её. Полный формат: [docs/spec.md](docs/spec.md#asdf-embedded-configuration).

### Lock-файл

`cl-repo sync` записывает замыкание зависимостей в `cl-repo.lock`. Пока lock актуален (содержимое `.asd`, `qlfile`, `qlfile.lock` и `cl-repo.conf` проекта не изменилось), sync ставит из него. Иначе он разрешает зависимости заново и перезаписывает lock. `--locked` завершается ошибкой, если lock не актуален; `--no-lock` его не использует. `cl-repo restore` заново ставит все записи lock. Пакеты, которые проект загружает из собственного дерева клиента, тоже фиксируются, с пометкой `:client-tree t`; если у клиента другая версия такого пакета, sync завершается ошибкой, пока `--client-tree install` или `--client-tree accept` не скажет, какую брать. Подробности: [docs/reference.ru.md](docs/reference.ru.md#lock-файл).

Система с нативными библиотеками или файлами cffi-grovel тоже получает свои опубликованные нативные файлы: `cl-repo sync` и `cl-repo test` копируют в checkout `native/` и `grovel-cache/` опубликованной версии, равной `:version` из `.asd` checkout, так что чистый клон работает без C-тулчейна. Пишутся только файлы, которых в checkout нет; они перечислены в `.cl-repo-own-overlay.sexp`. Опубликованная копия ставится в `own-overlay/systems/` рядом с хранилищем систем, где поиск ASDF не находит её вместо checkout. Если такая версия не опубликована, выводится предупреждение, и запуск продолжается. `cl-repo run` и `cl-repo bundle` делают тот же sync. `--no-own-overlay` отключает это для любой из команд.

### Хранилище

Пакеты ставятся по одному разу на версию в `~/.local/share/cl-repository/systems/NAME/VERSION/` (`$XDG_DATA_HOME/cl-repository/systems/`, если задана `XDG_DATA_HOME`) и общие для всех проектов. Sync сверяет каждое установленное дерево с образом, который реестр отдаёт для его тега (или с digest из lock), и скачивает устаревшее заново: новое дерево распаковывается в `staging/` и встаёт на место, а старое уходит в `replaced/`, так что работающий Lisp сохраняет открытые файлы. Скомпилированные файлы лежат в `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`.

### Алиасы и поставщики

Один пакет может предоставлять несколько систем (`cffi` предоставляет `cffi-toolchain`, `cffi-libffi`, …). У каждого такого имени свой репозиторий с тем же образом под тем же тегом. Голое имя выбирает собственный релиз пакета, так что алиас, который другой пакет смонтировал под более высоким тегом, не побеждает. При публикации packager никогда не перезаписывает тег, где лежит образ другого пакета: он пропускает это имя с предупреждением. `CL_REPO_FORCE_ALIASES=1` снимает этот запрет, кроме собственного релиза предоставленного имени. Имена со слэшем (`foo/bar`) живут внутри пакета `foo`.

### Нативные overlays

Пакет — это OCI image index: один универсальный manifest с исходниками Lisp, затем по overlay-manifest на платформу с нативными библиотеками и результатом grovel. `cl-repo sync` ставит каждый overlay, подходящий машине, от общего к частному. Именованные overlays (`cuda`) ставятся только по запросу: `cl-repo sync --overlay cuda`. Результат grovel зависит от OS и arch, поэтому один overlay подходит любому Lisp. Overlays можно добавить уже после публикации исходников.

## Частые задачи

### Публикация

```sh
cl-repo publish                      # исходники и каждый overlay, чьи файлы есть
cl-repo add-overlay --os linux --arch amd64   # записать overlay в .asd (только правит файл)
cl-repo publish --overlay            # overlay, подходящий этой машине
cl-repo publish --force              # заменить опубликованную версию вместе с исходниками и overlay
```

Собранные библиотеки кладите в `lib/<key>/`, результат grovel — в `grovel/<key>/`. `cl-repo grovel` делает sync, загружает систему и пишет grovel-overlay. С `--registry` / `--namespace` публикация в другой реестр идёт так же. Подробности: [docs/reference.ru.md](docs/reference.ru.md#публикация).

### Тесты в CI

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

Workflow вызывает `cl-repo sync` и `cl-repo test`. Не копируйте в свой репозиторий `ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp`; настройки CI лежат в `.asd`. Публикация только исходников — `publish-source.yml`, нативных пакетов — `publish-native-package.yml`. Другие Lisp, свои job и маршрутизация macOS: [docs/ci.ru.md](docs/ci.ru.md).

`cl-repo test --coverage` (SBCL 2.6+) печатает покрытие выражений, ветвлений и строк собственного кода проекта; `--coverage-min N` — ошибка, если меньше N процентов, `--coverage-html` / `--coverage-lcov` пишут отчёты. В CI: `with: { coverage: "true" }`. Подробности: [docs/reference.ru.md](docs/reference.ru.md#покрытие).

Тестам, которые сверяются с эталоном на Python (`uv run --with psutil …`), нужен uv на раннере: `with: { uv: "true" }`. Тестам, которые разрешают Maven-артефакты через coursier: `with: { coursier: "true" }` (нативный `cs`, без JVM). Тестам, которые запускают Maven: `with: { maven: "true" }` (где `mvn` нет, как в Linux-контейнере, ставятся Temurin 21 и закреплённая версия Maven).

Переменные окружения для тестов, например по одной ноге на значение матрицы:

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

### Приватные пакеты

`cl-repo` скачивает анонимно, пока не найдёт учётные данные: `CL_REPO_REGISTRY_TOKEN`, затем `GITHUB_TOKEN` в GitHub Actions, затем `config.json` от `docker login`. `cl-repo publish` отправляет пакет с теми же учётными данными.

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

Подробности: [docs/reference.ru.md](docs/reference.ru.md#приватные-пакеты).

### Освободить место

```sh
cl-repo prune                         # показать версии, которые больше ничему не нужны
cl-repo prune --lock ../other-project # оставить и то, что в lock того проекта
cl-repo prune --delete                # удалить их (cl-repo gc — та же команда)
```

`prune` оставляет самую новую и последнюю установленную версию каждой системы, всё, что названо в lock и qlfile, и системы самого клиента. Он также показывает деревья, которые ремонт перенёс в `replaced/`.

### Обновление

- **Зависимости:** пакеты из lock сохраняют свои версии. Удалите `cl-repo.lock` и запустите `cl-repo sync`, чтобы разрешить все пакеты до новейших опубликованных версий.
- **Клиент:** запустите строку установки ещё раз.

## Дальше

- [docs/reference.ru.md](docs/reference.ru.md): все команды и опции, переменные окружения, правила sync и lock, `cl-repo test` и `cl-repo run`, работа с сетью, OCICL, защита систем.
- [docs/ci.ru.md](docs/ci.ru.md): готовые workflow и actions, образ `ci-base`, другие Lisp, self-hosted macOS.
- [docs/ci-native-publish.ru.md](docs/ci-native-publish.ru.md): сборка и публикация нативных overlays из матрицы.
- [docs/spec.ru.md](docs/spec.ru.md): формат OCI, якоря, формат lock, конфигурация в `.asd`.
- [docs/requirements/](docs/requirements/overview.ru.md): требования и правила для нативных библиотек.
- [docs/tutorial-local-testing-docker-act.ru.md](docs/tutorial-local-testing-docker-act.ru.md): локальный запуск workflow через Docker и `act`.

### Примеры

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

## Системы в этом репозитории

| Система | Описание |
|--------|----------|
| `cl-oci` | CLOS-библиотека, моделирующая спецификации OCI Image и Distribution |
| `cl-oci-client` | HTTP-клиент OCI Distribution Spec v1.1 |
| `cl-repository-packager` | ASDF-плагин + build matrix для упаковки CL-систем как OCI-артефактов |
| `cl-repository-client` | Клиентская библиотека + CLI для установки пакетов из OCI registry |
| `cl-repository-ql-exporter` | Массовый экспорт из Quicklisp/Ultralisp в OCI-артефакты |

## Разработка

Нужны [Roswell](https://github.com/roswell/roswell) и [qlot](https://github.com/fukamachi/qlot).

```sh
qlot install
qlot exec ros run
```

Также можно использовать devcontainer (VS Code / Cursor с Roswell + Alive).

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

## Лицензия

MIT
