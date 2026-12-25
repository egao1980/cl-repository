# A child Lisp inherits the image's setup (cl-repository#527)

A test or a tool that starts a child of its own Lisp needs the child to see
the same systems and fasls as the image that `cl-repo test` / `cl-repo run`
started. Today the image is set up by `--eval` forms on its command line
(`fresh-image-setup-forms`): ASDF, the fasl-key output translations, the fasl
lock, quiet-deps, the source registry, the own-copies / pinned install-tree
search function. A child cannot see them. Copying
`asdf:*source-registry-parameter*` and the translations by hand broke on
0.34.27 (`Package CL-REPO-FASL-KEY does not exist`, lisp-mcp#146), and lisp-mcp
now works around it (lisp-mcp#147).

## API

In `cl-repository-client/project`, exported:

- `(image-setup-file forms)` → the pathname of a Lisp file that holds FORMS
  (a list of strings, each one form, as `fresh-image-setup-forms` returns),
  one per line, in order, nothing else. Loading the file with `cl:load` in a
  plain Lisp (no client, no Quicklisp) gives it that setup.
  - Content-addressed: `<XDG cache>/common-lisp/cl-repo/image-setup/<hex>.lisp`,
    `<hex>` the SHA-256 of the text (`crypto-protocol`). The same FORMS give the
    same path; other FORMS another one. An existing file is not rewritten. A
    new one is written atomically (`atomic-file`), so concurrent runs never
    see half a file.

Environment variable `CL_REPO_IMAGE_SETUP`: the native namestring of that file.

- `cl-repo test` sets it in the environment of the test image it starts (and
  in its own process for an in-process run, `CL_REPO_TEST_IN_PROCESS=1` or a
  Lisp that runs in process). The file holds exactly the image's
  `fresh-image-setup-forms`.
- `cl-repo run` sets it for the command it starts, from the same forms the
  run image gets.
- Children inherit it. A child does `(require :asdf)` (or not, the first form
  requires it) and `(load (uiop:getenv "CL_REPO_IMAGE_SETUP"))`.

## Locked decisions

- The interface is the file and the variable. A child needs no client
  package. No new package, no form-returning function besides
  `image-setup-file` itself.
- The forms are the image's own: nothing is added for the child, nothing is
  left out (quiet-deps included). Loading the file twice does no harm.
- The fasl key is the child's own (the forms load `fasl-key.lisp` by absolute
  path): a child with Slynk or Swank gets its debugger suffix (#439), as the
  test image would.
- No backward compatibility: lisp-mcp's workaround (lisp-mcp#147) and
  repl-protocol's own-runtime fallback move to the variable in their own
  issues, filed when this ships.

## Tests

`tests/client/image-setup-test.lisp` (sealed): the file's contents and path,
a plain SBCL child that loads it, and, inside `cl-repo test`, the test image's
own `CL_REPO_IMAGE_SETUP` read by a child.
