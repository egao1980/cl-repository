---
system: cl-repository-client
test-system: cl-repository-client/tests
brief: image-setup-brief.md
---

cl-repository#527: a child Lisp started by a test or tool loads
`$CL_REPO_IMAGE_SETUP` and gets the image's setup (source registry, fasl
translations, own copies).

Implement `image-setup-file` in `cl-repository-client/project` (exported), and
set `CL_REPO_IMAGE_SETUP` for the `cl-repo test` image (in-process runs too)
and the `cl-repo run` command, as `image-setup-brief.md` says. Sealed tests:
`tests/client/image-setup-test.lisp`; the rest of the client suite stays
green. Demo: a Rove test that starts a child SBCL with the variable and loads a
project system there.
