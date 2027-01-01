# Справочник cl-repo

Языковые версии: English (`reference.md`), Russian (`reference.ru.md`), Japanese (`reference.ja.md`).

[README](../README.ru.md) — краткая версия. Здесь подробности о клиенте `cl-repo`: команды, опции, переменные окружения и то, как работают sync, lock, тесты и сеть. CI описан в [ci.ru.md](ci.ru.md), формат пакетов — в [spec.md](spec.md).

- [Зачем cl-repo](#зачем-cl-repo)
- [Установка клиента](#установка-клиента)
- [Клиент через oras](#клиент-через-oras)
- [Другие Lisp: CCL](#другие-lisp-ccl)
- [Команды](#команды)
- [Автодополнение в оболочке](#автодополнение-в-оболочке)
- [Проекты](#проекты)
- [Sync и хранилище](#sync-и-хранилище)
- [Lock-файл](#lock-файл)
- [cl-repo test](#cl-repo-test)
- [Запуск Lisp](#запуск-lisp)
- [Версии](#версии)
- [Публикация](#публикация)
- [Удаление старых версий](#удаление-старых-версий)
- [Приватные пакеты](#приватные-пакеты)
- [Сеть](#сеть)
- [Загрузка пакетов OCICL](#загрузка-пакетов-ocicl)
- [Защита систем от обновления](#защита-систем-от-обновления)
- [Переменные окружения](#переменные-окружения)

## Зачем cl-repo

Quicklisp отлично подходит для старта с библиотеками Common Lisp, но у него есть ограничения. Он предоставляет единый курируемый срез, который обновляется раз в месяц — невозможно зафиксировать `cffi` на 0.24.1, пока у коллеги 0.25, и нет lockfile для воспроизводимых сборок. Ещё важнее то, что нет встроенной истории для нативных зависимостей. Если библиотека оборачивает C-библиотеку через CFFI, каждому пользователю нужны корректные headers и toolchain компилятора, чтобы запустить groveler локально. На «чистой» CI-машине эта стоимость настройки быстро растёт.

`cl-repo` идёт другим путём: каждая CL-система упаковывается как OCI-артефакт — тот же формат, что и Docker-образы. Вы публикуете пакет в любой container registry (GHCR, Docker Hub, Harbor в вашей организации) и получаете обратно по точным тегам версий. Registry, который уже используется для контейнеров, одновременно становится вашим Lisp package registry. Никаких дополнительных серверов, новых аккаунтов или собственного протокола.

Ключевая практическая выгода — **platform overlays**. Каждый пакет может включать предсобранные `.so`/`.dylib`/`.dll` и pre-groveled CFFI output для конкретных сочетаний OS/arch (linux/amd64, darwin/arm64 и т. д.). Они собираются один раз в CI и распространяются вместе с исходниками. Когда кто-то выполняет `cl-repo install cffi` на Mac M1, клиент автоматически выбирает подходящий overlay — компилятор C при установке не нужен. Так как CFFI grovel output зависит от OS и архитектуры, но не от реализации CL, одного linux/amd64 overlay достаточно для SBCL, CCL и ECL. Для pure-Lisp систем overlays не нужны вообще — везде работает универсальный source manifest.

Если вы знакомы с qlot, `cl-repo` разделяет ту же проектно-ориентированную философию зависимостей, но заменяет транспортный слой. Там, где qlot тянет из Quicklisp и Ultralisp, `cl-repo` тянет напрямую из OCI registry. Также есть полная совместимость с [OCICL](https://github.com/ocicl/ocicl): пакеты `cl-repo` работают в клиенте OCICL и наоборот. А поскольку это стандартные OCI-артефакты, их всегда можно получить через `oras`, `crane` или `skopeo` вообще без Lisp-инструментов.

## Установка клиента

`install.sh` ставит клиент в `~/.cl-repository-client`, команду — в `~/.local/bin/cl-repo`. Для обновления запустите скрипт ещё раз. `~/.cl-repository-client` — символическая ссылка на каталог релиза в `~/.cl-repository-client.releases/`. Обновление собирает новый клиент в новом каталоге релиза, проверяет его через `cl-repo --version` и только потом одним переименованием направляет ссылку на него. Каждый `cl-repo` работает из того каталога релиза, с которым запустился, поэтому команда, запущенная во время обновления, сохраняет свой клиент, а неудачное обновление оставляет старый. Предыдущий релиз остаётся; более старые удаляются, когда не менялись час. При обновлении пакеты нового клиента скачивает уже установленный клиент (`cl-repo client-deps <каталог> <имена…>`, с версии 0.55.0): одно разрешение зависимостей, параллельная загрузка и кэш слоёв, меньше минуты вместо примерно шести. При первой установке, со старым клиентом, с `CL_REPOSITORY_PLATFORM` и при любой ошибке пакеты по одному скачивает `oras`.

`install.sh` читает `CL_REPOSITORY_DEST` (каталог клиента, абсолютный путь), `CL_REPO_BIN_DIR` (куда ставить `cl-repo`), `CL_REPOSITORY_CLIENT_VERSION` (OCI-тег, по умолчанию `latest`), `CL_REPOSITORY_REF` (git-ref для `setup-client.sh`, когда скрипт идёт через pipe, по умолчанию `main`) и `CL_REPOSITORY_PLATFORM` (`os/arch`, например `darwin/amd64`: платформа устанавливаемых нативных библиотек). По умолчанию нативные библиотеки ставятся для Lisp, который в Roswell стоит по умолчанию: его и запускает `cl-repo`. Записанный им `cl-repo` запускает клиента из того каталога, в который он установлен; `CL_REPOSITORY_DEST` при запуске указывает другой каталог ([#621](https://github.com/egao1980/cl-repository/issues/621)).

Сборка клиента ничего не печатает в stdout, где только вывод команды: `V=$(cl-repo --version)` получает строку версии и при первом запуске после обновления, который компилирует клиент. Вывод компилятора не показывается. `CL_REPO_VERBOSE=1` направляет его в stderr, а неудачная сборка выводит его в stderr перед ошибкой. Предупреждения самого cl-repo и библиотеки во время её загрузки по-прежнему идут в stderr.

Команда `cl-repo` запускает SBCL с кучей 4096 MB, как `sbcl-dynamic-space-mb` в CI (SBCL на macOS по умолчанию берёт 1 GB, и холодная компиляция большого набора тестов может её исчерпать). По умолчанию тестовый образ получает тот же размер. `CL_REPO_DYNAMIC_SPACE_MB=<MB>` задаёт другой размер. Пустое значение или `0` оставляет его Roswell и SBCL.

**Lisp самого клиента (#630).** `CL_REPO_HOST_LISP=<абсолютный путь к исполняемому файлу miser>` или этот путь единственной строкой в `~/.config/cl-repository/host-lisp` (`$XDG_CONFIG_HOME`) запускает сам клиент на [Miser](https://github.com/coalton-lang/miser). Переменная важнее файла; `roswell` или пустое значение означает Lisp по умолчанию в Roswell. Проекты остаются на Lisp по умолчанию в Roswell: `cl-repo.lock`, оверлеи и тестовый образ не меняются. Для `load`, `grovel`, `bundle`, `test --coverage` и `test` с `CL_REPO_TEST_IN_PROCESS` клиенту нужен Lisp проекта, поэтому они остаются на Lisp из Roswell. Если файла нет, это не Miser или система — Windows, `cl-repo` сообщает об этом и берёт Lisp из Roswell.

## Клиент через oras

Клиент — обычный OCI-образ, поэтому `oras` может скачать его без `install.sh`: чтобы закрепить версию, положить клиент в свой каталог или загрузить его в свой Lisp.

**Образ.** `ghcr.io/egao1980/cl-repository/cl-repository-client` — публичный пакет, для pull вход не нужен. У каждого релиза есть тег с номером версии. `latest` — маленький якорь без файлов; его аннотация `org.opencontainers.image.version` называет новейший релиз. Релиз — это image index с одним манифестом для всех платформ и одним слоем, `cl-oci-<version>.tar.gz`. Слой распаковывается в `cl-oci-<version>/`: там `.asd` и исходники `cl-oci`, `cl-oci-client`, `cl-repository-client`, `cl-repository-packager` и `cl-repository-ql-exporter`, лаунчер в `roswell/` и `qlfile` со списком зависимостей клиента. Самих зависимостей (около 50 пакетов) в образе нет. Это отдельные пакеты в `ghcr.io/egao1980/cl-systems`.

В `client-dependencies.txt` записываются версии зависимостей ASDF на момент публикации. Если рядом установлено несколько версий, лаунчер и клиент выбирают указанную версию, а при её отсутствии — самую новую из доступных. Это правило действует только в дереве клиента.

```sh
IMAGE=ghcr.io/egao1980/cl-repository/cl-repository-client
oras repo tags $IMAGE                                                  # все релизы и latest
V=$(oras repo tags $IMAGE | grep -v '^latest$' | sort -V | tail -1)   # новейший релиз (0.27.73 на момент написания)
```

**Только исходники клиента.** `oras pull` тега релиза сохраняет слой файлом; распакуйте его куда угодно. Pull тега `latest` ничего не сохраняет: у якоря нет слоёв.

```sh
oras pull $IMAGE:$V -o /tmp/cl-repo-pull
mkdir -p ~/cl-repo-src && tar -xzf /tmp/cl-repo-pull/cl-oci-$V.tar.gz -C ~/cl-repo-src
```

**Клиент с зависимостями.** `setup-client.sh`, скрипт, который запускают `install.sh` и CI-actions, делает pull через `oras`: клиент, затем каждый пакет из его `qlfile` с зависимостями, а для пакетов с нативным overlay — overlay для того Lisp, который будет загружать клиент. Платформу скрипт спрашивает у этого Lisp (по его `*features*`): у Lisp по умолчанию в Roswell или у того, который назван в `CL_REPOSITORY_LISP` (`ccl-bin`). `CL_REPOSITORY_PLATFORM=os/arch` задаёт платформу без вопроса. Пакет без overlay для этой платформы ставится без нативных библиотек, и скрипт об этом пишет: библиотеки тогда берутся из системы. Нужны bash, `oras` и python3. Сначала скрипт очищает `CL_REPOSITORY_DEST`, поэтому дайте ему отдельный каталог.

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/.github/actions/setup-client/setup-client.sh -o setup-client.sh
CL_REPOSITORY_DEST=$HOME/cl-repo-client CL_REPOSITORY_CLIENT_VERSION=$V bash setup-client.sh
```

После этого в `~/cl-repo-client` лежат `cl-oci-$V/` и по каталогу `NAME-VERSION/` на каждую зависимость. Тот же скрипт есть в исходниках клиента, в `.github/actions/setup-client/`. Для обновления запустите его снова с новой версией.

**Собранный клиент (CI).** В CI actions этих pull не делают. После каждого релиза `publish-client-bin.yml` публикует для каждой платформы скомпилированное дерево клиента одним слоем: `ghcr.io/egao1980/cl-repository/cl-repo-bin:<version>-<os>-<arch>` (неизменяемый) и `:latest-<os>-<arch>`, для `linux/amd64`, `linux/arm64`, `darwin/arm64` и `windows/amd64`. Дерево — то, что `setup-client.sh` распаковывает для этой платформы, плюс `_fasl/<implementation identifier>/` с fasl SBCL (`sbcl-bin` из Roswell на Linux и Windows, SBCL из Homebrew на macOS). `setup-client` и `setup-lisp` (вход `prebuilt`, по умолчанию `auto`) тянут его по digest в `~/.cache/cl-repo-ci/client-bin/<digest>/` и ставят туда `CL_REPOSITORY_DEST`. Self-hosted runner этот каталог сохраняет, hosted runner восстанавливает его из `actions/cache`. Action `ci` направляет дерево с `_fasl/` туда, так что SBCL загружает клиент без компиляции; другой Lisp или другая версия SBCL компилирует его один раз в свой подкаталог `_fasl/`. Дерево исходников тянется, если для версии клиента и платформы Lisp нет тега (клиент до первого собранного релиза, CCL `darwin/amd64` под Rosetta), если задан `prebuilt: "false"` или `CL_REPO_CLIENT_PREBUILT=false`, или если `pull-deps` равен `"false"`. `latest` и закреплённая `CL_REPOSITORY_CLIENT_VERSION` дают одну и ту же версию на обоих путях. С собранным клиентом выставляется `CL_REPOSITORY_CLIENT_DIGEST`.

**Команда.** Лаунчер клиента, `roswell/cl-repo`, запускает CLI на Lisp, который в Roswell стоит по умолчанию, так же как `cl-repo`, который пишет `install.sh`. В tar-файле у него нет права на выполнение, поэтому запускайте его через `sh`:

```sh
export CL_REPOSITORY_DEST=$HOME/cl-repo-client
sh $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo --version
sh $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo sync
```

**Из Lisp.** Добавьте каталог в source registry ASDF и загрузите `cl-repository-client`; его пакет называется `cl-repo`. Пишите формы отдельными формами верхнего уровня: пакет `cl-repo` появляется только после загрузки клиента.

```lisp
(require "asdf")
(asdf:initialize-source-registry
 `(:source-registry (:tree ,(namestring (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")))
                    :ignore-inherited-configuration))
(asdf:load-system "cl-repository-client")
(cl-repo:ensure-default-registry)           ; ghcr.io / egao1980/cl-systems
(cl-repo:cmd-install "alexandria")          ; в хранилище, как `cl-repo install alexandria`
(cl-repo:configure-asdf-source-registry)    ; теперь ASDF видит хранилище
(asdf:load-system "alexandria")
```

Для проекта `(cl-repo:cmd-sync :directory #p"/path/to/project/")` делает то же, что `cl-repo sync` в его каталоге: ставит зависимости, пишет `cl-repo.lock` и добавляет проект и зависимости в source registry, так что дальше работает `(asdf:load-system "my-project")`. Пакеты попадают в хранилище (`$XDG_DATA_HOME/cl-repository/systems/`), как и при `install.sh`.

**Установка для нового образа.** В клиенте получите оба значения за один вызов. Передайте второе значение дочернему процессу как данные, например запишите его через `write` и прочитайте в дочернем процессе.

```lisp
(multiple-value-bind (names registry)
    (cl-repo:ensure-systems '("alexandria") :for-image :fresh)
  (format *error-output* "Подготовлены системы ~S~%" names)
  (write registry :readably t))
```

В новом образе инициализируйте ASDF полученной формой до первого поиска систем.

```lisp
(require :asdf)
(asdf:initialize-source-registry registry)
(asdf:load-system "alexandria")
```

Реестр содержит только каталоги выбранных версий в текущем хранилище и игнорирует унаследованную конфигурацию. Дочернему процессу нужен доступ к этим путям. Клиент использует уже установленные подходящие версии и проверяет их транзитивные зависимости OCI без загрузки систем. Системы из поставки Lisp остаются доступны. Если обязательный пакет доступен только вне хранилища, разрешение зависимостей завершается ошибкой. Режим по умолчанию `:for-image :current` учитывает системы, видимые в текущем образе.

## Другие Lisp: CCL

Кроме SBCL, CI cl-repo проверяет CCL, ECL и ABCL ([ci.ru.md](ci.ru.md#другие-реализации)). Здесь используется Clozure CL (CCL) из Roswell (`ros install ccl-bin`); для ECL или ABCL подставьте их имена в Roswell (`ecl`, `abcl-bin`).

**JNA на ABCL.** CFFI на ABCL нужна JNA. Скрипт `cl-repo` и образы ABCL, которые он запускает, добавляют jar-файлы из `CLASSPATH` в загрузчик классов ABCL (Roswell запускает `java -jar`, а он `CLASSPATH` не читает). Если JNA там нет, берётся `jna-5.14.0.jar` из `~/.cache/common-lisp/cl-repo/jna/` или `~/.m2`, иначе он скачивается с Maven Central в этот кэш и сверяется с закреплённым SHA-256 ([roswell/abcl-jna.lisp](../roswell/abcl-jna.lisp)).

**Проект на CCL, клиент на SBCL.** Самый простой способ. `cl-repo ros` делает sync, затем запускает указанный Lisp с source registry проекта, а `-L ccl-bin` делает этим Lisp CCL:

```sh
cl-repo ros -L ccl-bin -e '(asdf:load-system "my-project")' -q
```

**Клиент в CCL.** Поставьте клиент [через oras](#клиент-через-oras) и загрузите его в CCL формами из «Из Lisp». В скрипте сделайте так, чтобы ошибка завершала процесс: отладчик CCL ждёт ввода, и скрипт без терминала может простоять в нём часами. Например, `sync.lisp`:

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

Сам CLI тоже работает в CCL: `ros -L ccl-bin +Q -- $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo.ros sync`. Лаунчер `roswell/cl-repo` и `cl-repo`, который пишет `install.sh`, всегда берут Lisp, который в Roswell стоит по умолчанию; `ros use ccl-bin` делает CCL умолчанием для всех команд `ros`. С 0.27.76 `cl-repo.ros` завершается с кодом 1, когда ошибка в CCL доходит до отладчика; раньше цикл отладчика CCL читал EOF из закрытого stdin, и команда завершалась с кодом 0 ([#310](https://github.com/egao1980/cl-repository/issues/310)).

Первая загрузка компилирует клиент и его зависимости в CCL и занимает несколько минут. Если нативные библиотеки клиента не загружаются, он предупреждает, что асинхронный HTTP-бэкенд недоступен, и использует dexador.

**Apple Silicon, CCL 1.14.** CCL 1.14 (2026-10-28) — первый релиз с нативными сборками darwin-arm64 и linux-arm64. `ccl-bin` из Roswell ставит их только из Roswell HEAD ([roswell#625](https://github.com/roswell/roswell/pull/625), после 26.10.119), пока не выйдет следующий релиз Roswell; Roswell 26.10.119 и старше ставит сборку x86_64, а его `ros` не запускает сборку arm64 ("ccl-bin/1.14 does not exist"). `setup-client.sh` спрашивает у этого CCL платформу и берёт overlay для darwin/arm64:

```sh
brew install --HEAD roswell          # or build Roswell from git
ros install ccl-bin/1.14             # заодно делает его Lisp по умолчанию (ниже)
ros -L ccl-bin/1.14 -e '(princ (lisp-implementation-version))' -q
# Version 1.14 (v1.14) darwinarm64
CL_REPOSITORY_DEST=$HOME/cl-repo-client-ccl CL_REPOSITORY_CLIENT_VERSION=$V CL_REPOSITORY_LISP=ccl-bin/1.14 bash setup-client.sh
# Native overlays for darwin/arm64 (from the Lisp (ros -L ccl-bin/1.14))
```

`ros install` ещё и делает установленный Lisp умолчанием Roswell, так что команда `cl-repo` и любой простой `ros` теперь запускают CCL 1.14; `ros use sbcl-bin` возвращает умолчанием SBCL. Roswell хранит умолчание в `~/.roswell/config`, и его читает каждый Roswell на машине, включая CI-раннеры под тем же пользователем.

**Бэкенд в CCL 1.14 arm64.** CCL 1.14 arm64 использует асинхронный бэкенд с http-backend-async ≥ 0.2.37. Overlay для arm64 с OpenSSL (cl-stack-ssl) и libuv (event-backend-libuv) загружаются, `ensure-http-backend` возвращает асинхронный бэкенд, а `cl-repo install cl-stack-zstd` по HTTPS и `cl-repo test` проекта, который его использует, проходят в CCL 1.14. Более старый http-backend-async там не компилируется: компилятор CCL 1.14 для arm64 падает на замыкании над 30 и более значениями ("vinsn immediate 260 (shift 0) out of range for operand class :SIMM9", [http-backend-async#101](https://github.com/egao1980/http-backend-async/issues/101); в CCL это исправлено после 1.14, а в 0.2.37 такого замыкания нет). Со старым http-backend-async клиент с 0.27.76 предупреждает, что асинхронный бэкенд недоступен, и использует dexador ([#309](https://github.com/egao1980/cl-repository/issues/309)); в 0.27.75 эта ошибка обрывает каждую команду, которая делает запрос, поэтому там задайте `CL_REPO_HTTP_BACKEND=dexador`.

**Apple Silicon, старый CCL (Rosetta).** `ccl-bin` из Roswell до 1.14, а также любой `ccl-bin` из Roswell 26.10.119 и старше — сборка x86_64, которая работает через Rosetta, и ей нужны нативные библиотеки x86_64. До 0.27.75 `setup-client.sh` выбирал их по `uname -m` (arm64), и CCL не мог загрузить клиент (`incompatible architecture`, [#301](https://github.com/egao1980/cl-repository/issues/301)). Исправлено в 0.27.75: скрипт спрашивает сам Lisp, поэтому назовите CCL и запускайте скрипт как обычно:

```sh
CL_REPOSITORY_DEST=$HOME/cl-repo-client-ccl CL_REPOSITORY_CLIENT_VERSION=$V CL_REPOSITORY_LISP=ccl-bin bash setup-client.sh
```

У пакетов OpenSSL и libuv пока нет overlay для darwin/amd64, поэтому такой CCL, как и CCL на Mac с Intel, использует системный OpenSSL и бэкенд dexador.

## Команды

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

`cl-repo --help` показывает все команды и опции. Кроме перечисленных выше: `load <names…>` (поставить, если нужно, и загрузить), `update` (все установленные системы), `list` (`--remote` спрашивает реестры), `search <query>`, `lock` (в проекте: sync, затем `cl-repo.lock` из замыкания его зависимостей; вне проекта lock всех установленных систем), `restore` (заново поставить все записи `cl-repo.lock`, актуален он или нет), `verify [name]` (сверить установленные системы с их файловыми манифестами), `config init` и `config show` (`cl-repo.conf`). `--registry <url>` и `--namespace <ns>` выбирают другой реестр (по умолчанию `https://ghcr.io` / `egao1980/cl-systems`). В `cl-repo --help` есть также `--quiet`, `--dry-run` и опции политики источников для `load` (`--with`, `--deny`, `--source`, …). Если система не загрузилась, `load` завершается с ненулевым кодом. Источнику `ql` нужен Lisp с загруженным Quicklisp; в командной строке его нет, и `load` сообщает об этом.

Опция, которой у команды нет, опция без значения или лишний аргумент останавливают команду до начала работы: код выхода 2 и ближайшая подходящая опция (до 0.49.0 их молча пропускали, [#618](https://github.com/egao1980/cl-repository/issues/618)). Опция и её значение — два аргумента: в zsh `$X` без кавычек со строкой `--lisp ccl-bin` — один. `info` тоже выходит с кодом 2, когда имени нет в реестре; различить их можно по сообщению.

`sync`, `test` и `grovel` принимают систему позиционным именем или через `--system NAME`. В каталоге с несколькими `.asd` команда `cl-repo test cl-oci-client` делает sync и тесты только этой системы.

`install` принимает имя, `name:version` или полную ссылку. `name:latest` (и `latest` в любом регистре, или `:latest` из Lisp) идёт по якорю имени системы к релизу, на который он указывает, так же как голое имя. `info` печатает image index релиза. Для якоря имени системы (`cl-repo info cffi-toolchain:latest`) он печатает имя системы, `alias-for` и версию из якоря, а затем этот релиз. `install` ставит и замыкание зависимостей поставленного (его `:depends-on`, без тестов) и ничего не загружает; `--no-deps` ставит только названные пакеты (до 0.33.0 это было поведением по умолчанию, #413). `load` ставит то же самое, затем загружает системы в процесс самого клиента.

## Сборка для другой платформы

```sh
cl-repo sync my-app --target emscripten/wasm32 --export build/systems
```

`--target <os/arch>` разрешает зависимости проекта для другой платформы ([#657](https://github.com/egao1980/cl-repository/issues/657)): зависимости `(:feature …)`, `#+` и `#-` следуют `*features*` целевой платформы, overlay выбираются для неё. Учитывается только она; `--lisp` тогда называет Lisp, который на ней работает:

| `--target` | Lisp |
| --- | --- |
| `emscripten/wasm32` | `miser` |
| `android/arm64`, `ios/arm64` | `ecl` |
| `linux/amd64`, `linux/arm64`, `darwin/amd64`, `darwin/arm64`, `windows/amd64` | `sbcl` |

Другая платформа или неизвестный для неё Lisp — условие `unknown-target`. Ничто из клиента и из Lisp этой машины не считается установленным. Пакеты ставятся в отдельное хранилище `cl-repository/targets/<os>-<arch>-<lisp>/systems/`. В `cl-repo.lock` платформа попадает в запись `:lisps` (`"miser-emscripten-wasm32"`), записи для других Lisp сохраняются: один lock служит обоим.

Пакет, который загружает сборка и для которого нет нативных файлов целевой платформы, отклоняется (условие `target-natives-missing`, код выхода 1, restart `continue`: продолжить с исходниками Lisp):

- у него есть overlay, но ни одного для этой платформы;
- в загружаемой системе есть компонент `:native-library` или grovel, который features платформы не исключают, и ничего готового для неё нет.

Исключите такую зависимость через `(:feature (:not :emscripten) "…")` или опубликуйте overlay для платформы. Тестовые системы не проверяются.

`--export <dir>` копирует исходники, которые загружает сборка, в `<dir>/<package>/`: без тестов, без систем из поставки Lisp и без самого проекта. Работает и без `--target`. `<dir>/closure.sexp` перечисляет пакеты с версией, digest и системами и не содержит путей этой машины. Укажите `<dir>` в `(:tree …)` source registry. Следующий экспорт заменяет каталог или оставляет его как есть, если пакеты те же. Каталог, в котором есть что-то ещё, отклоняется (`export-directory-in-use`).

Зависимости, которые package-inferred-system выводит из файлов, по-прежнему читаются с features того Lisp, на котором работает cl-repo.

## Автодополнение в оболочке

Сгенерируйте скрипт для своей оболочки. Для Bash или Zsh сохраните файл и добавьте строку `source` в `~/.bashrc` или `~/.zshrc` соответственно. В Zsh перед загрузкой файла выполните `autoload -Uz compinit && compinit`. Fish загружает файл автоматически. В PowerShell добавьте строку, начинающуюся с точки, в `$PROFILE`.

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

Скрипт содержит список установленных на момент генерации систем для `install`, `info` и `load`. Генератор читает только локальные имена. Он пропускает имена, которые начинаются с `-` или содержат символы, кроме латинских букв ASCII, цифр и `._+-/`. После установки систем или обновления клиента повторите команду генерации и откройте новую оболочку.

В Lisp вызов `(cl-repo:completion-script :bash :systems nil)` возвращает скрипт без имён систем. Чтобы задать варианты, передайте список строк. Если опустить `:systems`, генератор возьмёт локальный список.

## Новые проекты

```sh
cl-repo init my-lib                       # ./my-lib/
cl-repo init kv-protocol --template protocol
cl-repo init hello --template app --author "Ada" --description "Says hello"
cl-repo init                              # здесь; имя проекта — имя каталога
```

`init` пишет проект в форме first-party, и `cl-repo test` в нём проходит сразу после создания:

- `<name>.asd`: `:version "0.1.0"`, `:author`, `:license`, `:description`, `:depends-on` и `<name>/tests` на Rove со связью `test-op`. Без `:sources` (`:oci` — по умолчанию) и без свойств `:cl-repo`, пока проекту не нужен overlay (`cl-repo add-overlay`).
- `src/`, `tests/` (Rove), `README.md`, `LICENSE` (MIT), `.gitignore` (`cl-repo.lock`, `.cl-repository/`, fasl), `.gitattributes` (LF для `.lisp` / `.asd` / `.ros`).
- `.github/workflows/test.yml` (`test-system.yml`: Linux, macOS, Windows) и `publish-checkout.yml` (`publish-source.yml`, запуск вручную).

Шаблоны:

| `--template` | Что пишет |
|--------------|-----------|
| `library` (по умолчанию) | пакет с одной функцией и её тестом |
| `protocol` | обобщённые функции, базовое условие с рестартом `use-value`, эталонный бэкенд в памяти; `kv-protocol` называет условия `kv-error`, `kv-not-found` |
| `app` | командная строка на `cli-protocol` + `cli-backend-clingon`, `:entry-point "<name>:main"` |

Опции: `--dir <path>` (писать туда вместо `./<name>/`), `--author` (по умолчанию `git config user.name`), `--description`, `--license` (по умолчанию `MIT`; файл `LICENSE` пишется только для MIT).

Имя — имя системы ASDF: строчные буквы, цифры и `. _ + -`. В существующем каталоге (свежий клон) `README.md` и `LICENSE` остаются как есть, а в `.gitignore` / `.gitattributes` добавляются недостающие строки. Остальных файлов шаблона в каталоге быть не должно: иначе `init` перечисляет их и ничего не пишет (условие `project-file-exists`, подтип `init-error`).

## Проекты

Обычного `.asd` достаточно. `qlfile` и `qlfile.lock` в том же каталоге ставятся вместе с ним, каждая запись со своими зависимостями; каталог с одним только `qlfile` — тоже проект. Отсутствующее в реестре имя из `:depends-on` или qlfile публикуется, затем ставится, так что проектам, которых ещё нет в вашем реестре, не нужен сначала дистрибутив Quicklisp.

cl-repo читает `.asd` как данные. Форма `#.` пропускается и никогда не вычисляется, поэтому `.asd`, который строит пакет или значение через `#.`, всё равно отдаёт свои `:version` и `:depends-on`.

Реестр по умолчанию — `https://ghcr.io` / `egao1980/cl-systems`. Файлы конфигурации source-registry (`~/.config/common-lisp/source-registry.conf.d`) не читаются. Записи `:tree` / `:directory` из переданного `CL_SOURCE_REGISTRY` сохраняются после проекта, одинаково в sync, test и run.

Каждый образ, который запускает cl-repo (клиент, тестовый образ, Lisp из `cl-repo run`), компилирует в один каталог fasl, `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. В SBCL каждая компиляция там держит эксклюзивную блокировку своего fasl (`<fasl>.lock` рядом с ним), а каждая загрузка — разделяемую, так что параллельные запуски не удаляют fasl друг друга посреди загрузки. `<impl>` — implementation identifier из UIOP. В ECL после него идёт короткий хэш каталога библиотек сборки (`ecl-26.5.5-unknown-macosx-arm64-3fb08e56`): fasl ECL слинкован с конкретной libecl, поэтому две сборки ECL одной версии (Homebrew, Roswell) не должны делить fasl (#408).

## Sync и хранилище

Разрешение начинает с самой новой подходящей версии каждого пакета и подгружает более старые версии только вокруг конфликта. Пакет, которого нет в lock, sync разрешает до самой новой опубликованной версии, а не до самой новой установленной: более старая копия обновляется, установленная или из собственного дерева клиента (`~/.cl-repository-client`). Новая версия ставится в дерево установки, где проект ищет сначала, и попадает в lock. Пакет из lock сохраняет свою версию, а если ни один реестр недоступен, остаются установленные версии. `(:version name min)`, для которого опубликованы только более старые версии, завершается ошибкой `cl-repo: agent-tools 0.4.1 or later is required; the registry has 0.4.0 (published versions: 0.3.2, 0.4.0)` (условие `unsatisfied-dependencies`), и ничего из старой версии не ставится.

Голое имя означает собственный релиз пакета. Если более новый тег репозитория содержит образ другого пакета (смонтированный алиас: `blackboard-protocol:0.3.0` содержит `capability-protocol` 0.3.0, который тоже несёт `blackboard-protocol.asd`), теги выше самого нового собственного релиза пакета с чужими образами не рассматриваются. Этот релиз берётся из собственного якоря пакета, иначе — самый новый тег с образом самого пакета. Если якорь указывает на другой пакет (`cl-oci-client:latest` указывает на `cl-oci`), более новые теги остаются в выборе.

`cl-repo install` и `sync` создают по каталогу на версию в `~/.local/share/cl-repository/systems/NAME/VERSION/` (`$XDG_DATA_HOME/cl-repository/systems/`, если задана `XDG_DATA_HOME`). Каждый каталог установки записывает index digest, из которого он поставлен. Sync сравнивает каждое установленное дерево замыкания с образом, который в нём должен быть: digest из старого `cl-repo.lock` для этой версии, иначе тот, что реестр отдаёт для тега. Дерево с другим digest или без него скачивается заново. Новое дерево распаковывается в `staging/` рядом с `systems/`, вне дерева ASDF, и встаёт на место двумя переименованиями; старое уходит в `replaced/NAME/VERSION-STAMP/`. Lisp, загрузивший старое дерево, сохраняет свои открытые файлы и библиотеки. Sync делает эту проверку до обхода зависимостей, так что система, которую нёс старый образ, считается отсутствующей, и ещё раз после него.

Sync не обходит хранилище. Системы в нём берутся из списка файлов `.asd`, который есть у каждой установленной версии (`.cl-source-registry.cache`, иначе её манифест файлов); сканируется только каталог версии, где нет ни того ни другого или который изменили вручную после установки. Lisp проекта запускается с тем же списком, он лежит в `~/.cache/common-lisp/cl-repo/registry/`. Файла `.asd`, добавленного вручную во *вложенный* каталог установленной версии или собственного дерева клиента, в списке нет: `CL_REPO_FULL_RESCAN=1` включает полное сканирование ([#638](https://github.com/egao1980/cl-repository/issues/638)).

## Lock-файл

`cl-repo sync` (а значит, и `test`, и `run`) записывает замыкание зависимостей проекта в `cl-repo.lock`: для каждого пакета версию, index digest и реестр — ровно те версии, которые затем загружает реестр проекта. Пока lock актуален (содержимое `.asd` верхнего уровня, `qlfile`, `qlfile.lock` и `cl-repo.conf` проекта то же, что при его записи, и он фиксирует всё, до чего доходит обход зависимостей), sync ставит из него: без разрешения зависимостей и без списков тегов, а скачивается только отсутствующая локально версия, после проверки digest. Иначе sync разрешает зависимости и перезаписывает lock. `--locked` вместо разрешения завершается ошибкой, если lock не актуален. `--no-lock` разрешает, не читая и не записывая lock. `cl-repo restore` заново ставит все записи lock.

Собственные нативные файлы тестируемой системы (#506): когда `<system>.asd` верхнего уровня упоминает `:native-library`, `grovel-file`, `cffi-grovel` или слой overlay с ролью `"native-library"`, sync, test, run и bundle (по умолчанию включено, выключается `--no-own-overlay`) ставят ровно опубликованный `<system>:<:version из .asd>` для целевой платформы из реестров, разрешённых политикой источников, и копируют его файлы `native/` и `grovel-cache/` в checkout. Эта установка не попадает в `cl-repo.lock`. Существующий файл checkout никогда не перезаписывается; записанное перечислено в `.cl-repo-own-overlay.sexp`, `(:from "<каталог установки>" :files (...))`. Собранное в самом checkout важнее (#595): если есть файлы в `lib/<os>-<arch>/`, файлы `native/` не копируются, а если `grovel.lisp` отличается от опубликованного, не копируется `grovel-cache/grovel.cffi.lisp`; записанная ранее копия удаляется, пока она совпадает с опубликованным файлом. Если такой версии нет, выдаётся предупреждение `own-overlay-unavailable`, и запуск продолжается. Недоступный реестр сообщается и пропускается. `cl-repo grovel` их не копирует.

Время изменения файлов не учитывается (свежий checkout даёт всем файлам новое): lock записывает sha256 каждого из этих файлов (CRLF читается как LF) второй формой после записей, `(:inputs (("name" "sha256:…") …))`; старые клиенты читают только первую форму, поэтому такой lock они по-прежнему читают. Lock без этой записи (его написал старый клиент) актуален, если проходят остальные проверки, и sync, ставящий из него, добавляет запись, не меняя записи пакетов; `--locked` файл не трогает.

Запись без реестра и без digest (локальная установка), которая не установлена, делает lock неактуальным, и `--locked` на ней завершается ошибкой. Запись, версия которой не является тегом (пакет без `:version` ставится как `latest`), скачивается по digest.

Lock, в котором смешаны линии пакетов, тоже не актуален: старый многосистемный образ (`sql-backend-postgres:0.1.0` содержит `sql-protocol.asd` 0.1.0) рядом с более новым собственным пакетом того, что он содержит (`sql-protocol` 0.2.0). Sync сначала скачивает такой образ заново, если его дерево устарело, затем разрешает его до новейшей опубликованной версии и завершается ошибкой (условие `mixed-package-lines`), если набор всё ещё смешан. Две установки одних и тех же файлов линии не смешивают: если каждый файл собственной установки системы есть в другой установке байт в байт, другая установка — просто её комплект (импорты из одного checkout, `clack-handler-woo` внутри `woo`).

`latest` — подвижный тег: если он указывает на другой digest, чем записан в lock, скачивается записанный digest, пока реестр его отдаёт; если нет, lock не актуален и sync разрешает заново (`--locked` завершается ошибкой). Релизный тег с другим digest по-прежнему даёт ошибку (`lockfile-digest-mismatch`).

### Пакеты из собственного дерева клиента

Клиент держит свои зависимости (alexandria, babel, http-protocol, …) в `~/.cl-repository-client` (`CL_REPOSITORY_DEST`), и реестр проекта ищет в этом дереве после дерева установки. Пакет, который проект загружает оттуда, тоже фиксируется в lock: с версией клиента, пометкой `:client-tree t` и digest, на который указывает его тег; в дерево установки он не копируется ([#172](https://github.com/egao1980/cl-repository/issues/172)). Каждый sync сверяет такие записи с работающим клиентом:

- у клиента зафиксированная версия: она и используется;
- у клиента нет этого пакета: запись ставится как любая другая;
- у клиента другая версия (клиент обновили, или lock записан на машине с другим клиентом): sync завершается ошибкой `cl-repo.lock locks alexandria 1.0.1, but the client's own tree has alexandria 1.0.2, …` (условие `client-tree-version-mismatch`), так что проект никогда не запускается с другой версией, чем в lock. `--client-tree install` ставит зафиксированную версию в дерево установки, где проект ищет первым; `--client-tree accept` берёт копию клиента и записывает её в lock, в том числе с `--locked`. `CL_REPO_CLIENT_TREE=install|accept` делает то же. В Lisp это рестарты `install-locked-version` и `use-client-version`; при `*client-tree-accept-writes-lock*` = NIL `use-client-version` оставляет lock как есть. Sync с разрешением зависимостей так же сверяется со старым lock.

По умолчанию `error`. В CI action `ci` и готовые workflow по умолчанию используют `accept`, и там lock не записывается: job берёт клиента раннера и не трогает закоммиченный `cl-repo.lock` ([#375](https://github.com/egao1980/cl-repository/issues/375), [CI](ci.ru.md#записи-lock-из-дерева-клиента)). Sync с разрешением зависимостей (lock не актуален) по-прежнему пишет новый lock в checkout, как любой такой sync.

Выпуск клиента ниже границы `:version`, которую задаёт проект или одна из его зависимостей, не используется никогда: `accept` тогда ставит версию из `cl-repo.lock`. Если и она слишком старая, sync разрешает зависимости заново. Если не выходит ни то, ни другое, ошибка называет эту границу ([#620](https://github.com/egao1980/cl-repository/issues/620)).

Если версия пакета в lock ниже такой границы, а выпуск клиента ей удовлетворяет, значит, lock устарел. Тогда sync останавливается до установки чего-либо, в том числе с `--client-tree install`, и называет все такие пакеты: версию в lock, версию клиента и нужную версию (condition `locked-releases-below-floor`). Чтобы обновить lock, выполните ту же команду с `--client-tree accept` (берёт версии клиента и обновляет `cl-repo.lock`) или удалите `cl-repo.lock` и выполните `cl-repo sync` (разрешает все пакеты заново). Sync, который и так разрешает зависимости заново, старые версии не берёт ([#624](https://github.com/egao1980/cl-repository/issues/624)).

В lock, записанном старым клиентом, таких записей нет. Он остаётся актуальным, а sync без `--locked` их добавляет.

Если проект загружает из дерева клиента пакет, чью зависимость он берёт из дерева установки, а клиент загружает свою копию этой зависимости (более новую или зафиксированную в lock), этот пакет тоже ставится в дерево установки, с версией клиента. У образа проекта и клиента один корень fasl, и иначе проект перекомпилировал бы копию клиента против другой зависимости, чем у клиента ([#182](https://github.com/egao1980/cl-repository/issues/182)).

Если проект загружает сам работающий клиент (`pins-test` из cl-stack зависит от `cl-oci-client`), то каждый другой пакет, который он взял бы из дерева установки в зафиксированной версии, какой нет в дереве клиента, тоже считается расхождением: старый lock с `encoding-protocol` 0.12.0 рядом с клиентом, собранным на 0.19.0, падает так же, до запуска образа. `accept` берёт выпуск клиента для этого запуска и записывает его в lock как запись дерева клиента ([#564](https://github.com/egao1980/cl-repository/issues/564)).

## cl-repo test

Чтобы задать размер кучи для отдельного процесса SBCL с тестами, добавьте в `defsystem` выбранной системы в файле `.asd` параметр `:properties (:cl-repo (:test (:dynamic-space-size "12GB")))`. Укажите положительное целое число и сразу за ним `MB` или `GB` в любом регистре (1 GB = 1024 MB). Это значение имеет приоритет над унаследованным размером и `CL_REPO_DYNAMIC_SPACE_MB`, даже если Roswell запускает другую версию SBCL. Настройка не влияет на клиент, тесты в его процессе и другие реализации Lisp.

`cl-repo test` запускает тесты в свежем образе того же SBCL, которому передаётся только source registry, поэтому собственные системы клиента (dexador, cl+ssl и его OpenSSL) там не загружены. `CL_REPO_TEST_IN_PROCESS=1` запускает их в образе клиента. При этом компиляция зависимостей проекта не печатает заметки компилятора, style-warning и строки `; compiling file`; настоящие предупреждения зависимостей печатаются, а собственные файлы проекта печатают всё. `CL_REPO_VERBOSE=1` печатает и заметки зависимостей.

`CL_REPOSITORY_LISP` (или `cl-repo test --lisp <name>`) задаёт Lisp из Roswell, на котором идут тесты, как в CI: `CL_REPOSITORY_LISP=ecl/26.5.5 cl-repo test`. Если это не тот Lisp, на котором работает клиент, тестовый образ запускается как `ros -L <name> +Q`; sync по-прежнему идёт в клиенте. Команда печатает Lisp перед тестами (`; cl-repo: testing <system> in a fresh image (ros -L ecl/26.5.5)`), и образ сам называет себя (`; cl-repo: test image: ECL 26.5.5`). Тесты, которые должны идти в образе клиента (`CL_REPO_TEST_IN_PROCESS=1`), не могут сменить Lisp и завершаются ошибкой «cannot test on <name>» (условие `test-lisp-unavailable`, рестарт `continue` запускает их здесь). Покрытие на Lisp, отличном от SBCL, даёт `coverage-unsupported`.

Зависимости `(:feature …)` тоже следуют за этим Lisp (#469). `cl-repo sync --lisp <name>`, `cl-repo test --lisp <name>`, `cl-repo install <ref> --lisp <name>`, `CL_REPOSITORY_LISP` и `cl-repo run -- ros -L <name> …` берут запись `(:feature EXPR DEP)`, если EXPR верно для этого Lisp или для Lisp, на котором работает клиент. Клиент один раз спрашивает у этого Lisp его `*features*` и встроенные системы (`ros -L <name> +Q`) и для имени с версией хранит ответ в `$XDG_CACHE_HOME/cl-repository/lisp-features/`. Если спросить нельзя, сигнализируется `lisp-features-unavailable` (рестарт `use-running-lisp`). `cl-repo.lock` тогда хранит объединение: запись `(:lisps (("sbcl" :features … :systems ()) ("ecl" :features … :systems ("sockets" …))))` после inputs и `:lisps ("ecl")` у каждой записи, нужной не всем этим Lisp. Sync из lock ставит только записи своих Lisp; sync с разрешением сохраняет Lisp, уже названные в lock. Lock без такой записи разрешён для Lisp клиента: с `--lisp` другого Lisp он не актуален («it was resolved for sbcl, not ecl»), и sync без `--locked` его перепишет. Система, встроенная в целевой Lisp (`miser-ffi` в Miser, `sockets` в ECL), для него считается установленной, как контрибы `sb-*` в SBCL: её не ищут в реестре и не пишут в lock. Sync только для Lisp клиента пишет lock как раньше.

При обходе зависимостей клиент читает списки `:depends-on` с `#+` и `#-` отдельно для каждой реализации. Например, для ECL и SBCL запись `:depends-on (#+ecl "foo" #-ecl "bar")` добавляет `foo` для ECL и `bar` для SBCL. Если выбрана другая реализация Lisp, клиент устанавливает зависимости проекта в `$XDG_DATA_HOME/cl-repository/targets/<os>-<arch>-<lisp>/systems/` и указывает этот каталог дочернему образу. Так оверлеи разных платформ и реализаций хранятся отдельно. При первой синхронизации для каждой реализации пакеты могут загрузиться повторно. Хранилище самого клиента остаётся в `cl-repository/systems/`.

Тестовый образ считается успешным, только если он завершился с кодом 0 и записал маркер завершения после возврата `asdf:test-system`. Образ, который завершился с кодом 0 посреди тестов, даёт ошибку «the test image exited before the test-op finished» (условие `test-image-exited-early`). Команда `cl-repo` проверяет то же самое, когда тесты идут в её собственном процессе (`CL_REPO_TEST_IN_PROCESS=1`, CCL, ECL, ABCL): для командной строки с `test` она создаёт пустой файл-маркер, называет его в `CL_REPO_TEST_MARKER` и запускает клиент дочерним процессом. Внешний `cl-repo test` пишет туда `started`, а после возврата тестов — `done`; код 0 при оставшемся `started` считается ошибкой. Action `ci` проверяет то же самое в фазе test.

Система без test-op завершается с кодом 0. Test-op, который не выполнил ни одного теста, считается ошибкой (#512): если во время test-op тестовый фреймворк сигнализирует предупреждение об отсутствии тестов, `cl-repo test` и действие `ci` завершаются с ошибкой "the test-op ran no tests" (условие `no-tests-ran`, рестарт `continue`), хотя test-op вернул управление. Это предупреждение `rove:no-tests-found`, экспортируемое начиная с Rove 0.15.1; со старым Rove ничего не обнаруживается. Список условий задаёт `*no-tests-conditions*`. Предупреждение о системе вне проекта (например, о тестовой системе, которую набор тестов создаёт во временном каталоге или без файла) не учитывается (#603).

### Покрытие

```sh
cl-repo test --coverage
cl-repo test --coverage-min 80 --coverage-html coverage/html --coverage-lcov coverage/lcov.info
```

`--coverage` компилирует собственный код проекта с sb-cover и печатает покрытие по каждому файлу и в сумме: выражения (мера самого sb-cover, как в его HTML-отчёте), ветвления и строки (из файла LCOV):

```
; cl-repo: coverage
  file                           expressions          branches             lines
  src/codec.lisp                   82.0% (415/506)      78.1% (50/64)        81.1% (167/206)
  src/cjk/big5-table.lisp           0.0% (0/2)             - (0/0)           0.0% (0/1070)
  src/percent.lisp                 94.4% (337/357)      93.5% (43/46)        92.2% (94/102)
  total                            79.0% (2666/3374)    73.0% (273/374)      16.8% (1184/7032)
```

Собственный код проекта — это все системы из checkout, которые загружает тестируемая система или её тестовые системы. Тестовые системы не считаются: цели её `test-op` (`:in-order-to ((test-op (test-op "foo/tests"))))`) и имена вроде `foo/tests` или `foo-test`. Зависимости вне checkout не инструментируются. Образ с покрытием компилирует в свой корень fasl, `$XDG_CACHE_HOME/common-lisp/cl-repo-coverage/<impl>/`, и перекомпилирует checkout при каждом запуске, так что в общем корне fasl инструментированных fasl не бывает.

Смотреть стоит на выражения. Счёт строк в Lisp грубый: одна форма занимает много строк, поэтому литерал-таблица на 1070 строк, которую sb-cover не отметил, весит 1070 строк и 2 выражения. Некоторые top-level формы, которые выполняются только при загрузке (`defpackage`, литерал-таблица), sb-cover не отмечает.

`--coverage-min N` завершает команду ошибкой, если общее покрытие выражений меньше N процентов (условие `coverage-below-minimum`, рестарт `continue`). `--coverage-html DIR` пишет HTML-отчёт sb-cover (`DIR/cover-index.html`), `--coverage-lcov FILE` — файл LCOV для Codecov, Coveralls или `genhtml`. Каждый из этих флагов включает покрытие. Отчёты пишутся и когда тесты падают.

Покрытию нужен SBCL 2.6.0 или новее (`sb-cover:lcov-report`) и свежий тестовый образ. На другом Lisp, на более старом SBCL или с `CL_REPO_TEST_IN_PROCESS=1` команда сразу завершается с ошибкой «test --coverage is not supported here: …» (условие `coverage-unsupported`). В CI задайте `coverage: "true"` или `coverage-min` для `test-system.yml` ([ci.ru.md](ci.ru.md#покрытие)).

## Сборка исполняемого файла

```sh
cl-repo bundle                    # dist/<name>/<name>
cl-repo bundle my-app --output out/ --compression
cl-repo bundle --gui --log-file my-app.log   # Windows: программа без окна консоли
```

`bundle` делает sync (из `cl-repo.lock`, если он актуален), загружает систему в свежем образе SBCL и сохраняет его как исполняемый файл, который вызывает точку входа системы. В `.asd` она задаётся собственными слотами ASDF:

```lisp
(defsystem "hello"
  :depends-on ("cli-protocol" "cli-backend-clingon")
  :build-pathname "bin/hello"      ; имя файла задаёт имя программы (по умолчанию — имя системы)
  :entry-point "hello:main"
  ;; необязательно, перекрывает то, что выше
  :properties (:cl-repo (:bundle (:name "hello" :compression t))))
```

Программа завершается, когда точка входа вернула значение: 0 для истинного результата, 1 для NIL. Необработанная ошибка печатает backtrace и даёт код 1. Командная строка — `(uiop:command-line-arguments)`; рантайм SBCL опции из неё не читает. `cl-repo init --template app` создаёт такой проект.

Нативные библиотеки, которые образ открыл из дерева установки или из checkout (компоненты asdf-native, CFFI), копируются в сборку: `dist/<name>/lib/` на Linux и macOS, рядом с исполняемым файлом на Windows. При старте программа открывает их оттуда в том порядке, в каком SBCL открывает их заново в сохранённом образе (порядок сборки: на macOS Security.framework подгружает системный LibreSSL, и OpenSSL из сборки должен идти раньше); библиотеки ОС (`/usr/lib`, `/System`, `C:\Windows`) и открытые по одному имени берутся там, где они есть на целевой машине. Записи CFFI о скопированных библиотеках затем указывают на файлы сборки, поэтому библиотека, которая загружает себя заново (`cl+ssl:reload`), открывает копию из сборки.

То, что скопированные библиотеки подключают не из ОС, тоже попадает в `lib/`. На macOS ссылки переписываются на `@loader_path/<file>` (`install_name_tool`, затем ad hoc `codesign`). На Linux такая библиотека открывается раньше тех, кому она нужна, по её пути в сборке. Библиотеки, которые не из ОС подключает сам рантайм SBCL (SBCL из Homebrew подключает `libzstd` из Homebrew), тоже копируются, и исполняемый файл сохраняется из копии рантайма, которая ищет их в `lib/` (macOS: `@executable_path/lib/`; Linux: `$ORIGIN/lib` через `patchelf`, а без него — предупреждение). Чтобы запустить программу в другом месте, копируйте весь каталог `dist/<name>/`; без нативных библиотек программа — это один исполняемый файл.

`bundle` также копирует файлы лицензий и уведомлений пакетов, из которых взяты эти библиотеки, в `dist/<name>/licenses/<package>/`: `LICENSE*`, `COPYING*`, `COPYRIGHT*`, `NOTICE*` и `THIRD-PARTY*` из корня пакета и всё, что лежит в его `LICENSES/`. Пакет — это система, в каталоге которой лежит библиотека, или её каталог (keg) в Homebrew. Если у пакета скопированной библиотеки таких файлов нет, предупреждение называет её. Чтобы уведомления готовой библиотеки попали в сборку, положите их в эти места в пакете, который её поставляет.

`--compression` (или `:compression t`) сжимает ядро, если SBCL собран с `:sb-core-compression`; иначе — предупреждение, и файл не сжимается. Нужен SBCL (иначе условие `bundle-unsupported`). Без `:entry-point` — `bundle-no-entry-point`, неудачная сборка — `bundle-build-failed` (все — `bundle-error`).

На Windows просматриваются таблицы импорта скопированных DLL: нужная им DLL, которая лежит рядом с ними, тоже копируется, а та, которой нет ни там, ни в составе Windows, названа в предупреждении. DLL, которые библиотека загружает позже (`LoadLibrary`, отложенный импорт), не видны.

**Вспомогательные программы и файлы данных.** То, что лежит рядом со скопированной библиотекой в каталоге `native/` или `lib/<os>-<arch>/` её пакета, копируется в тот же каталог, что и библиотека: программы (исполняемые файлы и скрипты, они остаются исполняемыми; на Linux и macOS их ссылки переписываются, как у библиотек) и файлы данных. Исходники, заголовки, статические библиотеки, библиотеки импорта и отладочные файлы не копируются и названы в строке вывода; файлы лицензий попадают в `licenses/`. Во время работы этот каталог — `(first cffi:*foreign-library-directories*)`.

**Программы для Windows без консоли.** `--gui` (или `:gui t`) собирает исполняемый файл для подсистемы Windows GUI: при запуске окно консоли не открывается. На других системах опция только записывается в `bundle.sexp`. У такой программы нет стандартного вывода, если его не дали при запуске; писать в стандартные потоки безопасно, вывод просто пропадает. `--log-file FILE` (или `:log-file "FILE"`) дописывает в этот файл то, что программа пишет в стандартный вывод и поток ошибок, включая предупреждения и backtrace необработанной ошибки, когда Windows не дала ей вывода. Относительное имя — в `%LOCALAPPDATA%\<name>\`. Перенаправленный поток (`my-app.exe > out.txt`) остаётся перенаправленным. Файл, который не удалось открыть, пропускается без ошибки.

```lisp
:properties (:cl-repo (:bundle (:gui t :log-file "hello.log")))
```

### Что лежит в каталоге

Последняя строка, которую `bundle` печатает в стандартный вывод, — каталог сборки, для скриптов. Инструменты, которые делают из него установщики и пакеты приложений, могут полагаться на такую раскладку:

| Путь | |
|---|---|
| `<name>` или `<name>.exe` | программа |
| `lib/` (Linux, macOS), рядом с программой (Windows) | библиотеки, вспомогательные программы, файлы данных |
| `licenses/<package>/` | файлы лицензий и уведомлений |
| `bundle.sexp` | манифест |

Манифест — один список свойств. Файлы — строки относительно каталога, с `/`:

```lisp
(:BUNDLE-FORMAT 1
 :NAME "hello" :SYSTEM "hello" :VERSION "1.0.0"
 :EXECUTABLE "hello.exe"
 :APPLICATION-TYPE :GUI            ; или :CONSOLE
 :OS "windows" :ARCH "amd64"
 :LISP (:TYPE "SBCL" :VERSION "2.6.11")
 :LIBRARIES ("cl-stack-webview.dll")
 :HELPERS ("cl-stack-webview-helper.exe")
 :DATA NIL
 :LICENSES ("licenses/cl-stack-webview/LICENSE"))
```

Могут появиться новые ключи. Если меняется смысл ключа, `:bundle-format` увеличивается.

Не поддерживается: иконки, пакеты `.app`, AppImage, архивы и установщики (их делают из этого каталога другие инструменты), CCL и ECL.

### Мир Miser для браузера

```sh
cl-repo bundle --target emscripten/wasm32 --miser ../miser --work /tmp/my-app-build
```

С `--target emscripten/wasm32` команда `bundle` сохраняет не исполняемый файл, а мир [Miser](https://github.com/egao1980/miser) ([#657](https://github.com/egao1980/cl-repository/issues/657)). Она экспортирует исходники сборки для этой платформы (см. [Сборка для другой платформы](#сборка-для-другой-платформы), отказы те же), загружает их на WebAssembly VM под Node.js, потому что features времени чтения должны быть целевыми, и сохраняет урезанный мир. Нужны Node.js и, в `--miser`, checkout после `make release` и `make wasm wasm-worker`; `asdf.lisp` для Miser лежит в `build/libraries/miser-asdf/` или задаётся через `--asdf <file>`.

```lisp
:properties (:cl-repo (:bundle (:name "app"
                                :keep-functions ("my-app:start" "my-app:entry")
                                :strip-level 3
                                :after-load "web/after-load.lisp")))
```

- `:entry-point` (в том числе из ASDF) — toplevel мира. `:keep-functions` — то, что JavaScript вызывает по имени. Нужно хотя бы одно из двух (`bundle-no-entry-point`).
- `:strip-level` или `--strip-level`, от 0 до 4, по умолчанию 3: что убирает `save-the-world` в Miser.
- `:after-load`: файл проекта, который VM загружает после системы и до сохранения мира. `cl-user::*bundle-directory*` — каталог, который станет bundle: записанные туда файлы войдут в него, например JavaScript загруженных систем.
- `--work <dir>` сохраняет исходники и скомпилированные файлы до следующего раза. Без него используется временный каталог, и всё компилируется заново. Мир запоминает имена некоторых из этих каталогов, поэтому выберите такой, в котором нет вашего имени. Вывод VM — в `log.txt`; при ошибке VM печатаются его последние строки (`bundle-build-failed`). В Windows этот каталог должен быть на диске, а не на сетевом ресурсе (`bundle-unsupported`); проект, `--miser` и `--output` могут быть на других дисках.

В каталоге лежат `<name>.mir`, `miser-worker.js`, `miser-worker.wasm`, файлы из `:after-load` и `bundle.sexp`. В манифесте `:EXECUTABLE NIL`, `:OS "emscripten"`, `:ARCH "wasm32"`, а вместо `:LIBRARIES`, `:HELPERS` и `:LICENSES` — ключи `:WORLD`, `:ENTRY-POINT`, `:KEEP-FUNCTIONS`, `:VM` (файлы), `:DATA` (остальные файлы) и `:PACKAGES` (имя и версия каждого пакета). Страница, скрипт worker и service worker — дело приложения. Выходной каталог, в котором есть файлы, но нет `bundle.sexp`, отклоняется (`export-directory-in-use`).

## Запуск Lisp

`cl-repo run -- <команда…>` делает sync и запускает команду. Lisp (ros, sbcl, ccl, ecl, abcl) стартует с уже настроенным source registry; `CL_SOURCE_REGISTRY` не экспортируется. `cl-repo ros …` — краткая форма `cl-repo run -- ros …` (то же для остальных Lisp). Ведущие `--system NAME` / `--overlay NAME` относятся к cl-repo; всё остальное уходит в Lisp без изменений, включая `--help` и `ros run`. `cl-repo ros` запускает Roswell с `+Q`, без Quicklisp: система, которой нет в реестре проекта, не загружается, а не приходит из дистрибутива Quicklisp в Roswell. `-Q` среди аргументов снова включает Quicklisp.

**Ошибки дают ненулевой код выхода.** Когда stdin не терминал (CI, pipe, `</dev/null`), у Lisp, который запускают `cl-repo run` / `cl-repo ros`, отладчик выключен: необработанная ошибка печатается (в SBCL с backtrace), и Lisp выходит с кодом 1 (#413). Раньше отладчик читал EOF и Lisp выходил с кодом 0, так что упавший шаг CI проходил. В терминале отладчик остаётся. `CL_REPO_DEBUGGER=1` оставляет его везде, `CL_REPO_DEBUGGER=0` выключает везде.

**Коды завершения на Windows.** `cl-repo run` завершается с кодом своей команды. `cl-repo.cmd` передаёт все 32 бита, поэтому аварийное завершение (`-1073740791`, 0xC0000409) отличается от упавшего теста (#614). Git Bash читает только 8 бит любого кода: там `cl-repo run` печатает больший код в поток ошибок и завершается с ненулевым кодом. Для `cl-repo.cmd`, установленного до версии 0.52.0, нужно ещё раз запустить `install.sh`.

**Дочерний Lisp получает настройку образа.** `cl-repo test` (тестовый образ или сам процесс клиента при `CL_REPO_TEST_IN_PROCESS=1`) и `cl-repo run` задают `CL_REPO_IMAGE_SETUP`: файл Lisp с формами настройки образа — ASDF, каталог fasl и его блокировка, quiet-deps, source registry, собственные копии (#527). Файл `cl-repo run` содержит всю стартовую форму образа, включая переключатель отладчика (#413). Lisp, который запускают тесты или команда, загружает его и видит те же системы и fasl; пакет клиента ему не нужен, повторная загрузка безвредна:

```lisp
(require :asdf)
(load (uiop:getenv "CL_REPO_IMAGE_SETUP"))
```

Файл лежит в `$XDG_CACHE_HOME/common-lisp/cl-repo/image-setup/<sha256>.lisp`, по одной форме в строке (`cl-repository-client/project:image-setup-file`).


## Версии

`cl-repo version` печатает `:version`, `cl-repo version 1.4.0` задаёт, `cl-repo version --bump major|minor|patch|revision` повышает (`revision` — четвёртая часть поверх upstream-релиза: `3.5.9` → `3.5.9.1`). Меняется только строка версии в `.asd`, код из файла не выполняется. Если `:version` не строковый литерал, указан дважды или зависит от `#+`/`#-`, команда отказывается и файл не трогает; `--system foo/bar` выбирает другой `defsystem`. Workflow публикации делает `cl-repo version "$V"` — без `sed` и скриптов синхронизации.

`cl-repo --version` (или `-V`) печатает сам клиент: релиз, из которого установлен его каталог, и каталог, `cl-repo 0.27.73 (/home/me/.cl-repository-client.releases/20261204T143713Z.PTmAet/cl-oci-0.27.73/)`. Клиент, запущенный из checkout, печатает `unknown version`.

## Публикация

Запустите `cl-repo lint` в каталоге проекта для проверки без доступа к сети.
Для каждого исполняемого файла без расширения в пакете исходников команда
ищет в том же каталоге одноимённый файл с расширением `.cmd`, `.bat`,
`.ps1`, `.exe` или `.ros` без учёта регистра. Например, для `bin/tool`
подойдёт `bin/tool.cmd`.

`cl-repo publish` выполняет ту же проверку перед отправкой исходников.
По умолчанию обе команды выводят предупреждения. Если для Windows нет
подходящего файла, `cl-repo lint --strict` и `cl-repo publish --strict`
завершаются с ошибкой. Проверка не меняет состав пакета.

Проверка пропускается в Windows, при публикации только overlay, в каталогах
`imports/` и для сторонних исходников. Признаками стороннего кода служат
путь `PKG_QLFILE` внутри `imports/`, удалённый репозиторий Git с именем
`upstream` или значение `true` в поле `repository.fork` локального события
GitHub Actions. В архиве или клоне только с `origin` этих сведений может
не быть. Чтобы пропустить проверку таких сторонних исходников, добавьте
`--third-party` к любой из двух команд.

Platform overlays аддитивны. Можно сначала опубликовать pure-Lisp пакет, а затем добавить platform-specific overlays (например, из CI job на разных OS/arch runner).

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

Для push используются учётные данные из раздела [Приватные пакеты](#приватные-пакеты): `CL_REPO_REGISTRY_TOKEN` (токен с `write:packages` для ghcr.io), `GITHUB_TOKEN` + `GITHUB_ACTOR` или `docker login`. Без них `cl-repo` предупреждает и отправляет анонимно: локальный реестр это примет, ghcr.io ответит 401.

2. **Соберите нативные библиотеки** на каждой целевой платформе (в CI или локально).

3. **Запишите overlay в `.asd`**, затем опубликуйте. `add-overlay` только правит файл, и только этот один overlay: остальные overlay, формы `#.`, комментарии, `#+` и вёрстка сохраняются. Вызов без флагов — os и arch этой машины. Любой из `--os`, `--arch`, `--lisp` оставляет только указанные части (флаг без значения — эта машина). Файлы кладите в `lib/<key>/`, grovel — в `grovel/<key>/`.

```sh
cl-repo add-overlay --os linux --arch amd64
cl-repo add-overlay --lisp ecl
cl-repo publish
cl-repo publish --overlay
```

`publish` пушит исходный манифест и каждый overlay, чьи файлы есть. `publish --overlay` пропускает исходники и пушит самое специфичное совпадение для этой машины. `publish --overlay cuda` пушит именованный overlay. `sync` ставит все подходящие безымянные overlay, от общего к частному. Имя вроде `cuda` не ставится, пока не вызван `cl-repo sync --overlay cuda`.

Пакет, предоставляющий несколько систем, пушится в свой основной репозиторий, затем монтируется в репозиторий каждого другого предоставленного имени без слэша под тем же тегом, и каждое имя получает якорь `latest` ([spec.md](spec.md#cross-repo-blob-mounting-for-multi-system-packages)). Перед монтированием packager смотрит, что сейчас лежит под этим тегом. Тег с образом другого пакета пропускается с предупреждением, и это имя сохраняет свой якорь `latest`. `CL_REPO_FORCE_ALIASES=1` (или `cl-repository-packager/publisher:*force-aliases*`) монтирует всё равно, кроме собственного релиза предоставленного имени, который никогда не перезаписывается.

Зависимости пакета — это зависимости его основной системы. Если вторичной системе из того же `.asd` (`foo/acp`) нужно больше, перечислите её, и установка принесёт её зависимости:

```lisp
(defsystem "foo"
  :properties (:cl-repo (:install (:with ("foo/acp"))))   ; или (:with :all): все вторичные, кроме тестовых
  ...)
```

`cl-repo publish foo/acp` публикует пакет `foo` с зависимостями `foo` и `foo/acp`.

## Удаление старых версий

`cl-repo install` и `sync` никогда не удаляют версии из хранилища. `cl-repo prune` показывает версии, которые больше ничему не нужны, и сколько места они занимают; `cl-repo prune --delete` удаляет их. Опубликованные копии, которые own overlay поставил в `own-overlay/systems/`, тоже очищаются: у каждой системы остаётся самая новая.

`prune` также показывает скомпилированные файлы, для которых исчезли каталоги исходников. Размеры для кешей cl-repo и ASDF выводятся отдельно. `--delete` удаляет эти файлы и опустевшие каталоги. Отсутствующие каталоги верхнего уровня и недоступные тома в `/Volumes`, `/mnt` или `/media` пропускаются. `--dry-run` всегда запрещает удаление.

На ABCL каждый образ загружает собственные копии fasl-файлов и удаляет их при выходе; копии принудительно завершённого образа, а на Windows и копию, ещё открытую при выходе, удаляет следующий образ ABCL при загрузке системы. `prune` также показывает копии, которые клиенты до версии 0.51.0 включительно оставили во временном каталоге.

```sh
cl-repo prune                         # только показать
cl-repo prune --lock ../other-project # оставить и то, что в lock того проекта
cl-repo prune --delete
```

Остаются: самая новая версия каждой системы (её загружает ASDF), последняя установленная версия, каждая версия из `cl-repo.lock`, `qlfile.lock` или `qlfile` в текущем каталоге и в каждом `--lock <файл или каталог проекта>`, и версии, из которых состоит работающий клиент. У проекта, где запускали sync, версии записаны в его `cl-repo.lock`; проекты в других местах передайте через `--lock`. Вместе с удалёнными версиями уходят provides-ссылки (`systems/X -> systems/NAME/`), нужные только им, и их fasl в `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. Команда также показывает (а с `--delete` удаляет) деревья, которые ремонт перенёс в `replaced/`, и деревья в `staging/` старше суток (неудачная установка). `--dry-run` вместе с `--delete` только показывает. `cl-repo gc` — та же команда. Релизы самого клиента (`~/.cl-repository-client.releases/`) не затрагиваются: старые удаляет `install.sh`.

## Приватные пакеты

`cl-repo` скачивает анонимно, пока не найдёт учётные данные для хоста реестра. Побеждает первый подходящий источник:

| Источник | Куда отправляется | Имя пользователя |
|---|---|---|
| `CL_REPO_REGISTRY_TOKEN` | хосты из `CL_REPO_REGISTRY_HOST` (через запятую, по умолчанию `ghcr.io`) | `CL_REPO_REGISTRY_USERNAME`, по умолчанию `x-access-token` |
| `GITHUB_TOKEN` вместе с `GITHUB_ACTOR` (GitHub Actions задаёт оба) | только `ghcr.io` | `GITHUB_ACTOR` |
| `auths` в `config.json` Docker (`$DOCKER_CONFIG`, иначе `~/.docker`), в том виде, в каком его пишет `docker login` | хост этой записи | из записи |

Пустая переменная считается незаданной. Credential helpers (`credsStore`, `credHelpers`) не читаются: вместо них задайте `CL_REPO_REGISTRY_TOKEN`. Учётные данные уходят на token endpoint реестра (или в сам реестр, если он просит Basic auth), ни на какой другой хост, и никогда не печатаются. Если реестр их отвергает, `cl-repo` останавливается с ошибкой, в которой названа переменная или файл, но не значение. Анонимного запроса вместо этого нет: он выдал бы приватный пакет за отсутствующий. Чтобы скачивать анонимно, уберите переменную. `cl-repo publish` отправляет пакет с теми же учётными данными. Публикация недостающей зависимости из `sync` / `test` остаётся анонимной.

Локально, через GitHub CLI (токену нужен `read:packages`):

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

Для CI см. [ci.ru.md](ci.ru.md#приватные-пакеты-в-ci).

## Сеть

**HTTP.** Запросы к реестру идут через `http-protocol` на асинхронном бэкенде cl-stack (`http-backend-async` × `event-backend-libuv`, TLS через `cl-stack-ssl`), если этот стек загружается; иначе — через `http-backend-dexador`. `CL_REPO_HTTP_BACKEND=async|dexador|auto` задаёт выбор явно. В CI-образах dexador остаётся, пока `setup-client` не умеет ставить нативные оверлеи. GET или PUT одного блоба может длиться до 3600 с вместе с телом (`CL_REPO_BLOB_TIMEOUT=<секунды>`).

**Кэши.** Один sync или install использует общий кэш списков тегов, конфигов, манифестов и токенов. На асинхронном бэкенде запросы к реестру идут до 50 одновременно в одном цикле событий (`CL_REPO_FETCH_JOBS`, 1 — по одному). Один sync или install держит этот цикл, а с ним и соединения, для всех своих запросов. Конфиги пакетов хранятся между запусками в `$XDG_CACHE_HOME/cl-repository/configs/` (`CL_REPO_CONFIG_CACHE=<каталог>` меняет место, `off` отключает). Запись используется только после того, как HEAD её тега вернул тот же дайджест, под которым она сохранена. Рядом, в `dependencies.sexp`, записано, от чего зависел каждый пакет при последнем чтении: следующее разрешение запрашивает эти пакеты вместе, но все ответы по-прежнему берёт из реестра. Скачанные манифесты, конфиги и слои хранятся в `$XDG_CACHE_HOME/cl-repository/oci/`, поэтому восстановление или установка во второе хранилище не скачивает их снова. Файлы лежат как `blobs/sha256/<hex>`, как в OCI image layout и в кэше oras: если задана `ORAS_CACHE`, cl-repo использует этот каталог вместе с oras. `CL_REPO_BLOB_CACHE=<каталог>` задаёт другой, `off` отключает хранение. Дайджест проверяется при каждом использовании, повреждённый файл скачивается заново. `cl-repo prune --delete` удаляет файлы старше 30 дней из собственного каталога cl-repo и не трогает каталог из `ORAS_CACHE` или `CL_REPO_BLOB_CACHE`. Один bearer-токен служит всем репозиториям реестра, если тот его принимает, иначе — по одному на репозиторий; токены повторно используются, пока они действуют (`CL_REPO_TOKEN_CACHE=0` это отключает). `CL_REPO_TRACE_HTTP=1` пишет каждый запрос к реестру в stderr.

**Без сети.** Повторы — для реестра, который отвечает. Запрос без ответа повторяется (через 1, 2 и 4 с), только если его реестр уже отвечал в этом запуске. Реестр, который ещё не отвечал, получает одну попытку; если она не удалась, cl-repo считает его недоступным: остальные запросы к нему 60 с завершаются сразу (условие `registry-unreachable`, подтип `registry-transport-error`), а в журнале он упоминается один раз. Соединение занимает не больше 10 с (`CL_REPO_CONNECT_TIMEOUT=<секунды>`, `0` — только общий тайм-аут запроса), так что и сеть, которая молча теряет пакеты, даёт ошибку за это время. Без сети sync, у которого все зависимости установлены, после одного неудачного запроса оставляет установленные версии. Sync, которому нужен неустановленный пакет, сразу завершается ошибкой с именем пакета и недоступного реестра. Sync по актуальному `cl-repo.lock`, все записи которого установлены, не отправляет ни одного запроса.

**Перегруженный реестр.** Если реестр отвечает 408, 429, 500, 502, 503 или 504, а также если PUT или POST остался без ответа, запрос отправляется снова до 4 раз (`CL_REPO_REGISTRY_RETRIES=<n>`, `0` — без повторов). Паузы удваиваются от 1 до 30 с со случайной поправкой или следуют `Retry-After` реестра (не больше 120 с). Это касается и публикации: блоб отправляется по своему дайджесту, манифест — по тегу или дайджесту, поэтому повтор безопасен. Ошибки аутентификации и прочие 4xx не повторяются. Когда повторы исчерпаны, ошибка называет запрос, его URL и статус (условие `registry-transient-error`, подтип `registry-error`, с перезапуском `retry`).

## Загрузка пакетов OCICL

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

## Защита систем от обновления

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

## Переменные окружения

| Переменная | Действие |
|---|---|
| `CL_REPO_VERBOSE=1` | Печатать вывод сборки клиента и заметки компилятора для зависимостей |
| `CL_REPO_DEBUGGER` | `1` оставляет, `0` выключает отладчик Lisp, который запускают `cl-repo run` / `ros`; не задана: отладчик остаётся, только если stdin — терминал ([Запуск Lisp](#запуск-lisp)) |
| `CL_REPO_TEST_IN_PROCESS=1` | Запускать `cl-repo test` в образе клиента |
| `CL_REPO_IMAGE_SETUP` | Задают `cl-repo test` / `cl-repo run`: файл настройки образа, который дочерний Lisp загружает через `load` ([Запуск Lisp](#запуск-lisp)) |
| `CL_REPO_TEST_MARKER` | Задаёт команда `cl-repo` для `test`: файл-маркер завершения |
| `CL_REPO_DYNAMIC_SPACE_MB` | Исходный размер кучи SBCL для клиента и тестового образа (по умолчанию 4096) |
| `CL_REPO_HOST_LISP` | Исполняемый файл Miser, на котором работает клиент; `roswell` — Lisp по умолчанию в Roswell |
| `CL_REPO_HTTP_BACKEND` | `async`, `dexador` или `auto` |
| `CL_REPO_FETCH_JOBS` | Параллельные запросы к реестру на асинхронном бэкенде (по умолчанию 50) |
| `CL_REPO_CONFIG_CACHE` | Каталог кэша конфигов пакетов или `off` |
| `CL_REPO_BLOB_CACHE` | Каталог кэша слоёв или `off` (по умолчанию `ORAS_CACHE`, если задана, иначе `$XDG_CACHE_HOME/cl-repository/oci/`) |
| `CL_REPO_TOKEN_CACHE=0` | Не использовать bearer-токены повторно |
| `CL_REPO_TRACE_HTTP=1` | Писать каждый запрос к реестру в stderr |
| `CL_REPO_CONNECT_TIMEOUT` | Секунды на соединение (по умолчанию 10) |
| `CL_REPO_BLOB_TIMEOUT` | Секунды на один GET или PUT блоба (по умолчанию 3600) |
| `CL_REPO_REGISTRY_RETRIES` | Повторы для перегруженного реестра (по умолчанию 4) |
| `CL_REPO_REGISTRY_TOKEN`, `CL_REPO_REGISTRY_HOST`, `CL_REPO_REGISTRY_USERNAME` | Учётные данные ([Приватные пакеты](#приватные-пакеты)) |
| `CL_REPO_FORCE_ALIASES=1` | Публикация: монтировать в предоставленные имена, чей тег занят другим пакетом |
| `CL_REPO_CLIENT_TREE` | `install`, `accept` или `error`: что делает sync, когда в собственном дереве клиента другая версия пакета, чем в `cl-repo.lock` ([Пакеты из собственного дерева клиента](#пакеты-из-собственного-дерева-клиента)). По умолчанию `error`; в action `ci` — `accept`, без записи lock |
| `CL_REPO_FULL_RESCAN` | Любое значение: после каждой установки сканировать всё хранилище, как до 0.27.74 (по умолчанию регистрируется только каталог новой установки) и не пользоваться списками файлов `.asd` (#638) |
| `XDG_DATA_HOME`, `XDG_CACHE_HOME` | Где лежат хранилище и кэши |
| `CL_REPOSITORY_DEST`, `CL_REPO_BIN_DIR`, `CL_REPOSITORY_CLIENT_VERSION`, `CL_REPOSITORY_REF` | `install.sh` ([Установка клиента](#установка-клиента)) |
| `CL_REPOSITORY_PLATFORM`, `CL_REPOSITORY_LISP` | `setup-client.sh`: платформа нативных overlay или Lisp в Roswell, у которого её спросить ([Клиент через oras](#клиент-через-oras)) |
| `CL_REPO_CLIENT_PREBUILT=false` | Actions `setup-client` / `setup-lisp` в CI: тянуть дерево исходников клиента, а не собранный клиент ([Клиент через oras](#клиент-через-oras)) |

У action `ci` свои переменные (`CL_REPO_CI_PHASE`, `CL_REPO_SYSTEM`, `CL_REPO_CI_WITH`, …); см. [`.github/actions/ci`](../.github/actions/ci/).
