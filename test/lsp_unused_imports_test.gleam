import compiler/compiler
import tools/lsp/unused_imports

pub fn removes_whole_import_and_adjacent_selective_members_test() {
  let path = "src/main.pooka"
  let source =
    "module main\nimport old\nimport birds.{Heron, Owl, Finch as Songbird} as b\nmain() { Songbird }\n"
  let parsed = compiler.check_editor_source(path, source).parsed.module
  let assert [old, birds] = parsed.imports
  let assert [heron, owl, _] = birds.items
  let removed = [
    old.span.start.byte_offset,
    heron.span.start.byte_offset,
    owl.span.start.byte_offset,
  ]
  let assert [#(_, _, ""), #(_, _, replacement)] =
    unused_imports.edits(path, source, removed)
  assert replacement == "import birds.{Finch as Songbird} as b"
}

pub fn keeps_module_alias_when_all_selective_members_are_unused_test() {
  let path = "src/main.pooka"
  let source = "module main\nimport birds.{Owl} as b\nmain() { b.sing() }\n"
  let assert [birds] =
    compiler.check_editor_source(path, source).parsed.module.imports
  let assert [owl] = birds.items
  let assert [#(_, _, "import birds as b")] =
    unused_imports.edits(path, source, [owl.span.start.byte_offset])
}
