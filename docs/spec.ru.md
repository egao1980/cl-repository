# Спецификация OCI-формата CL Repository (RU)

Исходный документ: `docs/spec.md`

## Кратко

- Пакет Common Lisp публикуется как **OCI Image Index**.
- Первый manifest — универсальный (без `platform`), далее идут platform overlays.
- `artifactType`: `application/vnd.common-lisp.system.v1`.
- Media type config-блоба:
  `application/vnd.common-lisp.system.config.v1+json`.
- Слои используют стандартный OCI layer media type.
- Для совместимости с OCICL source layer использует префикс `<name>-<version>/`.

## Структура

1. Image Index (верхний уровень)
2. Universal manifest (исходники)
3. Overlay manifests (os/arch/implementation-зависимые артефакты)

## Аннотации

- Стандартные OCI: `org.opencontainers.image.*`
- CL-специфичные: `dev.common-lisp.*`

## Нативные зависимости (cffi-libraries)

В config-блобе `cffi-libraries` сопоставляет каждой нативной библиотеке метаданные: `define-foreign-library`, `canary` и `search-path`. Это метаданные пакета: при установке клиент не выполняет кода. Загрузчик самой системы при загрузке через ASDF добавляет `search-path` в `cffi:*foreign-library-directories*` и загружает поставляемую библиотеку по абсолютному пути. В `.asd` запись допускается как имя-строка, так и `(имя . plist)`.

## Зависимости с `(:feature …)`

Зависимость ASDF `(:feature EXPR DEP)` сохраняет условие в `depends-on` config-блоба: `{"name": "pkg", "version": "ver", "feature": "(:or :win32 :windows)"}` (`version` необязателен). Клиент ставит такую зависимость, только если выражение выполняется для устанавливающего Lisp (`uiop:featurep`). Строка `feature`, которая не читается как feature-выражение, оставляет зависимость безусловной. Старые клиенты игнорируют `feature` и ставят зависимость везде (#406).

## CI потребителя (`:ci`)

`:properties (:cl-repo (:ci …))` в `.asd` — доп. поля для canned GH Action (`ci` / `test-system.yml`). `auto-package-spec` их игнорирует. Не копируйте `ci-install.lisp` по репозиториям. Системы, которые `test-op` основной системы называет в `:in-order-to` (`(test-op (load-op "foo/async/tests"))` или `(test-op (test-op "foo/test"))`), тоже обходятся вместе с их зависимостями.

## Slash-имена (`foo/bar`)

ASDF-вторичные системы (`ai-agent-protocol/mcp`) не могут быть отдельным GHCR-репозиторием. Они остаются в tar первичного пакета и в аннотации `provides`. Клиент мапит `foo/bar` → пакет `foo` (`oci-package-name`; `+` → `-plus-`, как `setup-client.sh`). Отдельные OCI-репозитории — только для имён без `/` (`cffi-toolchain`).

## `skip-catalog` и `:latest`

`skip-catalog` пропускает только общий `<ns>/catalog` (чужой `GITHUB_TOKEN` получает 403). Якорь `<ns>/<system>:latest` на репозитории пакета пишется всегда (токен owning-repo может писать).

## `cl-repo.lock`

S-выражение: список записей (`:system`, `:version`, `:index-digest`, `:registry`, …), за ним вторая форма `(:inputs (("name" "sha256:…") …))` — sha256 каждого `.asd` верхнего уровня, `qlfile`, `qlfile.lock` и `cl-repo.conf` проекта (CRLF читается как LF). Lock актуален, пока эти digest совпадают с файлами (плюс проверки замыкания, политики, линий и тегов); время изменения файлов не используется (#224). Старые клиенты читают только первую форму. Lock без `:inputs` актуален, если проходят остальные проверки; sync (не `--locked`) добавляет запись.

Запись может заканчиваться на `:client-tree t` (#172): проект загружает этот пакет из собственного дерева клиента (`CL_REPOSITORY_DEST`), а не из дерева установки. Версия — клиентская, digest и реестр — опубликованного тега, так что машина, у клиента которой нет пакета, ставит его как любую запись. Если у клиента другая версия, sync сигналит `client-tree-version-mismatch`. Старые клиенты читают такую запись как обычную.

## Монтирование алиасов

Пакет, предоставляющий несколько систем, монтируется в репозиторий каждого предоставленного имени под тем же тегом. Перед монтированием packager читает, что лежит под тегом; если там образ другого пакета, имя пропускается с предупреждением, и его якорь `:latest` не меняется (#287). `CL_REPO_FORCE_ALIASES=1` монтирует всё равно, но собственный релиз предоставленного имени не перезаписывает. Для голого имени (`latest`) теги выше собственного новейшего релиза пакета с чужими образами не выбираются.

## Хранилище

В `~/.local/share/cl-repository/` (`$XDG_DATA_HOME/cl-repository/`, если задана `XDG_DATA_HOME`) лежат `systems/`, `staging/` и `replaced/`. Каждая установка записывает index digest в `.cl-repo-digest`. Устаревшее дерево заменяется новым, распакованным в `staging/`, двумя переименованиями; старое уходит в `replaced/NAME/VERSION-STAMP/`. После каждой установки клиент добавляет в source registry ASDF только каталог новой установки. Всё хранилище он сканирует заново, только когда так нельзя (например, если registry переинициализировал кто-то другой), и в конце серии установок, если registry устарел. `CL_REPO_FULL_RESCAN` с любым значением включает полное сканирование после каждой установки, как до 0.27.74.

## Важно

Полные нормативные требования (media types, anchors/referrers, layer roles, примеры JSON) см. в `docs/spec.md`.
