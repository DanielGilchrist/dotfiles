/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

const FLAGS = [
  "abstract",
  "interface",
  "final",
  "sealed",
  "override",
  "overridable",
  "without_runtime",
];

const CONSTANT_ANNOTATIONS = ["requires_ancestor", "mixes_in_class_methods"];

module.exports = grammar({
  name: "sorbet_comment",

  extras: (_) => [/[ \t]/],

  rules: {
    source_file: ($) => seq($.comment_marker, $.annotation),

    comment_marker: (_) => "#",

    annotation: ($) => choice($.flag_annotation, $.constant_annotation),

    flag_annotation: ($) => seq("@", alias(choice(...FLAGS), $.flag)),

    constant_annotation: ($) =>
      seq(
        "@",
        alias(choice(...CONSTANT_ANNOTATIONS), $.annotation_name),
        ":",
        $.constant_path,
      ),

    constant_path: ($) =>
      seq(optional("::"), $.constant, repeat(seq("::", $.constant))),

    constant: (_) => /[A-Z][A-Za-z0-9_]*/,
  },
});
