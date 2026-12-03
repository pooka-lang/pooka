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

pub fn qualified_calls_only_suggest_modules_exporting_the_member_test() {
  use root <- support.with_directory("lsp-qualified-import")
  support.write(
    filepath.join(root, "pooka.toml"),
    "name = \"example\"\nversion = \"1.0.0\"\n[dependencies]\nstrings = { path = \"strings\" }\n",
  )
  support.write(
    filepath.join(root, "strings/pooka.toml"),
    "name = \"strings\"\nversion = \"1.0.0\"\n",
  )
  support.write(
    filepath.join(root, "strings/src/pooka/string.pooka"),
    "module string\nsplit(value, _) { [value] }\n",
  )
  support.write(
    filepath.join(root, "strings/src/pooka/decode/string.pooka"),
    "module string\nstring() { Nil }\n",
  )
  support.write(
    filepath.join(root, "strings/src/strings/widgets.pooka"),
    "module widgets\nmake() { 1 }\n",
  )
  let path = filepath.join(root, "src/main.pooka")
  support.write(path, "module main\nmain() { Nil }\n")
  let report =
    analysis.diagnostics(root, [
      #(
        path,
        "module main\nmain() { #(string.split(\"a,b\", \",\"), widgets.make()) }\n",
      ),
    ])
  assert string.contains(report, "Add import pooka/string")
  assert !string.contains(report, "Add import pooka/decode/string")
  assert string.contains(report, "Add import strings/widgets")
}

pub fn missing_offline_dependencies_do_not_hide_root_diagnostics_test() {
  use root <- support.with_directory("lsp-no-lock")
  support.write(
    filepath.join(root, "pooka.toml"),
    "name = \"example\"\nversion = \"1.0.0\"\n[dependencies]\npooka_stdlib = \">= 0.4.1 and < 1.0.0\"\n",
  )
  let path = filepath.join(root, "src/main.pooka")
  support.write(path, "module main\nmain() { Nil }\n")
  let initial =
    analysis.diagnostics(root, [#(path, "module main\nmain() { Nil }\n")])
  assert string.contains(initial, "\"diagnostics\":[]")
  let report =
    analysis.diagnostics(root, [#(path, "module main\nmain() { missing() }\n")])
  assert string.contains(report, "analysis.unknown_name")
  assert !string.contains(report, "project.dependency")
}

pub fn a_wrong_selective_import_can_be_repaired_without_removing_it_test() {
  use root <- support.with_directory("lsp-selective-import-repair")
  support.write(
    filepath.join(root, "pooka.toml"),
    "name = \"example\"\nversion = \"1.0.0\"\n",
  )
  support.write(
    filepath.join(root, "src/decode.pooka"),
    "module decode\nstring() { 1 }\n",
  )
  support.write(
    filepath.join(root, "src/pooka/string.pooka"),
    "module string\nsplit(value, _) { [value] }\n",
  )
  let path = filepath.join(root, "src/main.pooka")
  let source =
    "module main\nimport decode.{string}\nmain() { #(string(), string.split(\"a,b\", \",\")) }\n"
  support.write(path, source)
  let report = analysis.diagnostics(root, [#(path, source)])
  assert string.contains(report, "type.invalid_member_subject")
  assert string.contains(report, "Add import pooka/string")
  assert string.contains(report, "main() { #(string_value")
  assert string.contains(report, " as string_value}")
  assert !string.contains(report, "import pooka/string as")
}
