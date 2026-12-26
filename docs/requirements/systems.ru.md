# Системные требования/границы модулей (RU)

Исходный документ: `docs/requirements/systems.md`

## Подсистемы

- `cl-oci`: модель OCI (дескрипторы, manifests, index, config, serialization). Дайджесты SHA-256/SHA-512 — встроенный код crypto-protocol, без ironclad. `cl-oci/asd-reader` — единственное место, где читаются файлы `.asd`; код из них не выполняется.
- `cl-oci-client`: HTTP-клиент OCI Distribution Spec.
- `cl-repository-packager`: упаковка CL-систем в OCI.
- `cl-repository-client`: установка/резолв/CLI. Init-файлов нет: пакеты сами загружают свои нативные библиотеки.
- `cl-repository-ql-exporter`: экспорт Quicklisp/Ultralisp в OCI.

## Принцип

Подсистемы должны быть слабо связаны и переиспользуемы:
- transport отдельно от формата,
- packaging отдельно от install/runtime,
- exporter как bootstrap-механизм для экосистемы.

Для точных интерфейсов и требований по каждому модулю см. английскую версию.

(2026-08-14) HTTP в `cl-oci-client` / `ql-exporter`: `http-protocol` + `http-backend-dexador` (вместо прямого dexador).
