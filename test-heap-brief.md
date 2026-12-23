# SBCL test heap

## Locked decisions

The system selected by `cl-repo test` may declare `:properties (:cl-repo (:test (:dynamic-space-size "12GB")))` on its ASDF definition. Accept positive integer strings with a case-insensitive MB or GB suffix. Convert GB to 1024 MB per GB. Never interpret arbitrary text as runtime options.

For a fresh SBCL test image, use the project's declared size in place of the inherited or launcher default, including when Roswell selects an alternate SBCL. Keep the other runtime arguments. With the key absent preserve the current behavior including environment configuration. Leave the running client, in-process tests, other Lisps and bundle commands untouched.

For an invalid declaration on a fresh SBCL test, signal an error naming dynamic-space-size before launching the child. No new condition type or restart is needed. The test driver should exit with its usual error status. Use the project's existing metadata reader.

The Rove contract in tests/client/project-test.lisp checks actual child sizes, inherited defaults, in-process behavior, the parent's heap and malformed inputs.
