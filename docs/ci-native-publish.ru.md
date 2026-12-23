# Переиспользуемый GHA: публикация native OCI-пакетов (RU)

Исходный документ: `docs/ci-native-publish.md`

Актуальный packager сохраняет исходники и overlay уже опубликованной версии. При повторной публикации он добавляет только недостающие платформы, реализации Lisp и именованные варианты. Параметр `force: true` заменяет всю версию. Для старого закреплённого packager поведение не меняется.

## Назначение

Caller собирает native-артефакты `native-<os>-<arch>` → reusable workflow раскладывает `lib/<os>-<arch>/`, грузит packager через `setup-lisp` + `cl-repo:ensure-systems` (как `publish-source.yml`; без QL / apt SBCL / raw `oras pull`) и публикует пакет в `ghcr.io/<owner>/cl-systems/<package>:<version>`. Бинарники — overlay, Lisp — обычный `ros -l`.

Версия: вход `version`, иначе собираемый тег `v*`, иначе `:version` из `.asd`. Заданная версия записывается в staged `.asd` через `cl-repo version` — отдельный скрипт синхронизации версии в репозитории не нужен.

## Раскладки артефактов

| Раскладка | Содержимое `native-<os>-<arch>/` | Результат |
|-----------|----------------------------------|-----------|
| Flat | `libfoo.so` … | `lib/<os>-<arch>/` → роль `native-library` |
| Nested | `lib/` + `grovel/` | `native-library` + `cffi-grovel-output` |

Nested нужен пакетам с pre-groveled CFFI (event backends). Flat — путь OpenSSL / pure-native.

Библиотеки объявляются компонентами asdf-native `(:native-library "name")`: overlay каждой платформы — это каталог артефакта, а `:cffi-libraries` по умолчанию — имена компонентов. Системы без компонентов `:native-library` пишут `:cffi-libraries` / `:overlays` вручную ([native-deps.ru.md](requirements/native-deps.ru.md)).

Полный caller skeleton, inputs и контракт — в английской версии.

(2026-08-28) Дефолт `packager-tag` — **latest** (`v0.18.0` — PIS-зависимости + якорь `:latest` при skip-catalog).
(2026-08-27) Дефолт `sbcl-dynamic-space-mb` — **8192** (gzip CUDA-размера overlay убивает ~1GB heap). `ros dynamic-space-size=`.
(2026-09-01) packager грузится через `setup-lisp` + `ensure-systems`. Пин `0.10.0` — старый QL-workaround.
(2026-09-03) checkout `scripts/ci` — `job.workflow_sha` (сам reusable). `github.workflow_sha` — SHA caller'а, не подходит.
(2026-10-25) Входа `ci-ref` нет. Caller не может подменить checkout на другую ветку.
(2026-08-28) `:skip-catalog t` пропускает только общий `<namespace>/catalog`. Якорь `:latest` на репозитории пакета всё равно пишется.
