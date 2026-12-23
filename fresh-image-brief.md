# Private closure for a fresh Lisp image

## Locked decisions

`(cl-repo:ensure-systems systems :for-image :fresh)` resolves the requested OCI systems and their transitive dependencies into the current systems root. The first return value is the usual list of names. The second value is an ASDF source registry form suitable for passing to a fresh image. No extra call to the installer is needed to obtain it. Omission or `:current` keeps existing behavior. Signal an error on unknown modes.

The fresh mode must work when ASDF can see a copy in the client, when an unrelated version is already loaded, and when a root is installed but some dependencies are absent. It must reuse suitable versions in the destination and honor constraints and source policy. Preserve implementation-provided systems. Do not force a reinstall or load installed code into the caller.

Limit the registry to the resolved version directories and ignore inherited configuration. A later install of another version or a system supplied by the launcher must not change a fresh child's results. Use a deterministic order. Never claim a complete private registry when a required dependency can only be found outside that store. Use existing resolution errors where applicable. No new restarts.

The contract in tests/client/source-registry-test.lisp uses a scripted OCI registry, a client copy at 0.9, a destination at 1.0 and a subsequently installed sibling at 2.0. The second call must perform no package installation.
