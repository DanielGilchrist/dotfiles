; extends

((comment) @injection.content
  (#match? @injection.content "\\v^#\\s+\\@(abstract|interface|final|sealed|override|overridable|without_runtime|requires_ancestor|mixes_in_class_methods)>")
  (#set! injection.language "sorbet_comment"))
