# Shell completion

Export COMPLETION-SCRIPT (shell &key systems) from CL-REPO. Return a script string for :bash, :zsh, :fish or :powershell using cli-protocol 0.3.0 or newer and its public emit-completion interface. Honor the protocol's usage error and USE-VALUE restart for unsupported shells. No new condition hierarchy. Do not replace the argument parser.

Expose cl-repo completion <shell> with the four corresponding names. Write just the script to standard output, fail clearly and nonzero on invalid arguments, and preserve normal parsing and older-client bootstrap behavior. Document installation and regeneration. Include all documented commands, their applicable options, the shells, version --bump choices major, minor, patch and revision, prune --lock path completion, and system name candidates for install, info and load.

The optional systems list supplies candidate names, including NIL for no candidates. If omitted, take an offline snapshot of locally installed system names. Never execute a project or fetch registry data for candidates. Handle untrusted names safely in generated shell code. No extra shell backend dependency. Keep release and CI bootstrap able to load the new client even when the previous client lacks cli-protocol.
