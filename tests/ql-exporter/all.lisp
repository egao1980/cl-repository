(uiop:define-package :cl-repository-ql-exporter/tests/all
  (:use :cl)
  (:use-reexport
   :cl-repository-ql-exporter/tests/dist-parser-test
   :cl-repository-ql-exporter/tests/repackager-test
   :cl-repository-ql-exporter/tests/exporter-test
   :cl-repository-ql-exporter/tests/no-ironclad-test))
