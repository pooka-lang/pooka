import tools/lsp/organize_imports

pub fn sorts_and_deduplicates_imports_with_aliases_test() {
  let source =
    "module main\n\nimport zoo as z\nimport animals/cat.{Cat as Kitten}\nimport zoo as z\n\nmain() { Nil }\n"
  let assert Ok(#(13, _, text)) =
    organize_imports.edit("src/main.pooka", source)
  assert text == "import animals/cat.{Cat as Kitten}\nimport zoo as z"
}

pub fn keeps_commented_imports_in_place_test() {
  let source =
    "module main\n\nimport zoo\n// used by the next declaration\nimport cat\n"
  assert organize_imports.edit("src/main.pooka", source) == Error(Nil)
}
