import filepath
import gleam/string
import support
import tools/lsp/analysis

pub fn suggests_each_visible_export_in_the_unsaved_file_test() {
  use root <- support.with_directory("lsp-missing-import")
  support.write(
    filepath.join(root, "pooka.toml"),
    "name = \"example\"\nversion = \"1.0.0\"\n",
  )
  let path = filepath.join(root, "src/main.pooka")
  support.write(path, "module main\nmain() { Nil }\n")
  support.write(
    filepath.join(root, "src/first.pooka"),
    "module first\nanswer() { 1 }\n_hidden() { 2 }\n",
  )
  support.write(
    filepath.join(root, "src/second.pooka"),
    "module second\nanswer() { 2 }\n",
  )
  let report =
    analysis.diagnostics(root, [
      #(path, "module main\nmain() { #(answer(), _hidden()) }\n"),
    ])
  assert string.contains(report, "Add import first.{answer}")
  assert string.contains(report, "Add import second.{answer}")
  assert !string.contains(report, "Add import first.{_hidden}")
}
