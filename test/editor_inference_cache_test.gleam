//// Remember yesterday's reading, but check what changed.
////
//// The language server checks the whole project after every edit. Editor
//// checks reuse a module's report when its source and the interfaces it
//// imports are unchanged, so an edit infers only what it can affect. A changed
//// public signature must still reach every importer.

import builder/check
import builder/infer
import diagnostics/diagnostic
import gleam/list
import gleam/string
import support

fn editor(directory: String) -> infer.Report {
  let assert Ok(checked) = check.check_project(directory)
  let assert Ok(report) = infer.preview_in_editor(checked)
  report
}

fn broken(report: infer.Report) -> Bool {
  diagnostic.has_errors(report.diagnostics)
}

fn project(directory: String) {
  support.write(
    directory <> "/pooka.toml",
    "name = \"editor_cache\"\nversion = \"1.0.0\"\n",
  )
  support.write(
    directory <> "/src/numbers.pooka",
    "module numbers\n\npub_double(value: Int) -> Int { value * 2 }\n\ndouble(value: Int) -> Int { pub_double(value) }\n",
  )
  support.write(
    directory <> "/src/report.pooka",
    "module report\n\nimport numbers\n\ntotal() -> Int { numbers.double(21) }\n",
  )
  support.write(
    directory <> "/src/unrelated.pooka",
    "module unrelated\n\nanswer() -> Int { 42 }\n",
  )
}

pub fn an_unchanged_project_is_not_inferred_again_test() {
  use directory <- support.with_directory("editor_cache_unchanged")
  project(directory)
  let first = editor(directory)
  assert !broken(first)
  let second = editor(directory)
  assert second.checked_modules == []
  assert second.diagnostics == first.diagnostics
}

// A body edit leaves the interface its importers see unchanged.
pub fn a_body_edit_infers_only_its_module_test() {
  use directory <- support.with_directory("editor_cache_body")
  project(directory)
  let _ = editor(directory)
  support.write(
    directory <> "/src/numbers.pooka",
    "module numbers\n\npub_double(value: Int) -> Int { value + value }\n\ndouble(value: Int) -> Int { pub_double(value) }\n",
  )
  assert editor(directory).checked_modules == ["numbers"]
}

// A changed signature reaches its importer, which reports the new mismatch,
// and the repair clears it again.
pub fn a_signature_edit_rechecks_importers_test() {
  use directory <- support.with_directory("editor_cache_signature")
  project(directory)
  let _ = editor(directory)
  support.write(
    directory <> "/src/numbers.pooka",
    "module numbers\n\npub_double(value: Int) -> Int { value * 2 }\n\ndouble(value: String) -> String { value }\n",
  )
  let changed = editor(directory)
  assert list.sort(changed.checked_modules, string.compare)
    == ["numbers", "report"]
  assert broken(changed)
  project(directory)
  let repaired = editor(directory)
  assert !broken(repaired)
}
