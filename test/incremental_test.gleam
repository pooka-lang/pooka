//// Yesterday's work is useful only while its assumptions still hold.
////
//// Compare reused builds with changed sources, interfaces, foreign inputs and
//// compiler identities. Missing or corrupt cache data must trigger a safe
//// rebuild. A failed attempt must not replace the stamp or artifacts of a
//// successful earlier build.
////
//// ```text
//// unchanged inputs -> reuse
//// changed assumptions -> invalidate affected work
//// failed rebuild -> keep the last successful stamp
//// ```

import builder/build
import builder/infer
import builder/layout
import builder/stamp
import builder/type_cache
import cli/command
import compiler/analysis/module
import compiler/codegen/beam
import compiler/parser/ast
import filepath
import gleam/dict
import gleam/list
import gleam/option.{None}
import gleam/string
import project/dependency
import project/native_component
import project/package
import project/project
import simplifile
import support

fn setup(directory: String) {
  support.write(
    directory <> "/pooka.toml",
    "name = \"app\"\nversion = \"0.1.0\"\n",
  )
  support.write(
    directory <> "/src/main.pooka",
    "module main\nmain() { echo 42 }\n",
  )
}

/// Read the actual per-module BEAM bytes from a build report. Comparing these
/// snapshots checks artifact preservation rather than relying only on a reuse
/// flag.
fn binaries(report: build.Report) {
  list.map(report.modules, fn(name) {
    let assert Ok(bytes) =
      simplifile.read_bits(layout.beam(report.layout, name))
    #(name, bytes)
  })
}

pub fn type_cache_key_tracks_resolved_imports_and_filtered_test_declarations_test() {
  let text = "module main\nimport helper\nmain() { helper.value() }"
  let syntax = support.parse(text)
  let assert [imported] = syntax.imports
  let import_path =
    ast.ModulePath(..imported.module, segments: ["lib", "helper"])
  let resolved =
    ast.Module(..syntax, imports: [ast.Import(..imported, module: import_path)])
  let original = module.SourceModule("main", "src/main.pooka", syntax)
  let qualified = module.SourceModule(..original, syntax: resolved)
  assert type_cache.key(original, text, [])
    != type_cache.key(qualified, text, [])
  assert type_cache.key(original, text, [])
    != type_cache.key(original, text <> "\n", [])

  let text = "module sample_test\ntest \"sample\" { assert True }"
  let syntax = support.parse(text)
  let development =
    module.SourceModule("sample.spec", "src/sample.spec.pooka", syntax)
  let production =
    module.SourceModule(
      ..development,
      syntax: ast.Module(..syntax, declarations: []),
    )
  assert type_cache.key(development, text, [])
    != type_cache.key(production, text, [])
}

pub fn build_snapshot_retains_the_bytes_it_fingerprinted_test() {
  use directory <- support.with_directory("snapshot_sources")
  setup(directory)
  let path = filepath.join(directory, "src/main.pooka")
  let assert Ok(project) = project.load(directory)
  let assert Ok(graph) = package.resolve(project, False)
  let assert Ok(#(before, sources)) = stamp.snapshot_with_sources(graph, "prod")
  assert stamp.snapshot(graph, "prod") == Ok(before)
  assert dict.get(sources, filepath.join(graph.root.root, "src/main.pooka"))
    == Ok(<<"module main\nmain() { echo 42 }\n":utf8>>)
  support.write(path, "module main\nmain() { echo 43 }\n")
  assert stamp.snapshot(graph, "prod") != Ok(before)
}

pub fn unchanged_build_reuses_the_whole_pipeline_and_preserves_artifacts_test() {
  use directory <- support.with_directory("incremental_noop")
  setup(directory)
  let assert Ok(first) = build.build(directory)
  assert !first.reused
  let original = binaries(first)
  let assert Ok(second) = build.build_tests(directory)
  assert second.reused
  assert second.compiled == []
  assert second.compiled_foreign == []
  assert second.checked == first.checked
  assert second.diagnostics == first.diagnostics
  assert binaries(second) == original
  assert support.execute(second.directory, "pooka@app@main", []) == Ok("42\n")
}

pub fn changed_interfaces_are_checked_and_clean_builds_agree_test() {
  use directory <- support.with_directory("incremental_interfaces")
  setup(directory)
  support.write(
    directory <> "/src/helper.pooka",
    "module helper\nanswer() { 41 }\n",
  )
  support.write(
    directory <> "/src/main.pooka",
    "module main\nimport helper\nmain() { echo helper.answer() }\n",
  )
  let assert Ok(_) = build.build(directory)
  support.write(
    directory <> "/src/helper.pooka",
    "module helper\nanswer() { 42 }\n",
  )
  let assert Ok(changed) = build.build(directory)
  assert !changed.reused
  assert changed.compiled == ["pooka@app@helper"]
  let expected = binaries(changed)
  assert support.execute(changed.directory, "pooka@app@main", []) == Ok("42\n")
  let assert Ok(Nil) = simplifile.delete(directory <> "/build")
  let assert Ok(clean) = build.build(directory)
  assert binaries(clean) == expected
  support.write(
    directory <> "/src/helper.pooka",
    "module helper\nanswer(value: Int) { value }\n",
  )
  let assert Error(incremental_error) = build.build(directory)
  let assert Ok(Nil) = simplifile.delete(directory <> "/build")
  let assert Error(clean_error) = build.build(directory)
  assert incremental_error.diagnostics == clean_error.diagnostics
}

pub fn cached_syntax_uses_current_exports_and_rebuilds_after_corruption_test() {
  use directory <- support.with_directory("incremental_source_cache")
  setup(directory)
  let entry = directory <> "/src/main.pooka"
  let helper = directory <> "/src/helper.pooka"
  let cache = directory <> "/build/structure/dev"
  support.write(
    entry,
    "module main\nimport helper.{answer}\nmain() { echo answer() }\n",
  )
  support.write(helper, "module helper\nanswer() { 41 }\n")
  let assert Ok(_) = build.build(directory)
  let assert Ok(entries) = simplifile.read_directory(cache)
  assert list.length(entries) == 2

  support.write(helper, "module helper\nreplacement() { 42 }\n")
  let assert Error(failure) = build.build(directory)
  assert list.any(failure.diagnostics, fn(item) {
    item.id == "analysis.unknown_imported_name"
  })

  list.each(entries, fn(entry) {
    support.write(cache <> "/" <> entry, "incomplete cache data")
  })
  support.write(helper, "module helper\nanswer() { 43 }\n")
  let assert Ok(rebuilt) = build.build(directory)
  assert rebuilt.compiled == ["pooka@app@helper"]
  assert support.execute(rebuilt.directory, "pooka@app@main", []) == Ok("43\n")
}

pub fn compact_analysis_reports_rebase_transitive_generic_imports_test() {
  use directory <- support.with_directory("incremental_compact_analysis")
  setup(directory)
  support.write(
    directory <> "/src/base.pooka",
    "module base\nclass Box(a) { let value: a\nnew(item: a) { self.value = item } }\nlabel() { 1 }\n",
  )
  support.write(
    directory <> "/src/helper.pooka",
    "module helper\nimport base\nbox(value: a) -> base.Box(a) { base.Box(value) }\n",
  )
  support.write(
    directory <> "/src/main.pooka",
    "module main\nimport helper\nmain() { echo helper.box(42).value }\n",
  )
  let assert Ok(_) = build.build(directory)
  support.write(
    directory <> "/src/base.pooka",
    "module base\nclass Box(a) { let value: a\nnew(item: a) { self.value = item } }\nlabel() { 2 }\n",
  )
  let assert Ok(preview) = infer.preview(directory)
  assert preview.checked_modules == ["base"]
  let assert Ok(updated) = build.build(directory)
  let expected = binaries(updated)
  assert support.execute(updated.directory, "pooka@app@main", []) == Ok("42\n")
  let assert Ok(Nil) = simplifile.delete(directory <> "/build")
  let assert Ok(clean) = build.build(directory)
  assert binaries(clean) == expected
}

pub fn foreign_source_headers_and_valid_but_replaced_beams_are_tracked_test() {
  use directory <- support.with_directory("incremental_foreign")
  setup(directory)
  support.write(
    directory <> "/src/main.pooka",
    "module main\nexternal Math from erlang \"math_helper\" { answer() -> Int }\nmain() { echo Math.answer() }\n",
  )
  support.write(
    directory <> "/ffi/math_helper.erl",
    "-module(math_helper).\n-export([answer/0]).\n-include(\"value.hrl\").\nanswer() -> ?VALUE.\n",
  )
  support.write(directory <> "/ffi/value.hrl", "-define(VALUE, 41).\n")
  let assert Ok(first) = build.build(directory)
  assert first.compiled_foreign == ["math_helper"]
  let assert Ok(second) = build.build(directory)
  assert second.reused
  support.write(
    directory <> "/src/other.pooka",
    "module other\nanswer() { 1 }\n",
  )
  let assert Ok(added) = build.build(directory)
  assert added.compiled_foreign == []
  support.write(directory <> "/ffi/value.hrl", "-define(VALUE, 42).\n")
  let assert Ok(updated) = build.build(directory)
  assert updated.compiled_foreign == ["math_helper"]
  assert updated.compiled == []
  assert support.execute(updated.directory, "pooka@app@main", []) == Ok("42\n")

  let assert Ok(old_foreign) =
    beam.compile_foreign_erlang(directory <> "/ffi/math_helper.erl")
  support.write(directory <> "/ffi/value.hrl", "-define(VALUE, 99).\n")
  let assert Ok(wrong_foreign) =
    beam.compile_foreign_erlang(directory <> "/ffi/math_helper.erl")
  support.write(directory <> "/ffi/value.hrl", "-define(VALUE, 42).\n")
  let assert Ok(Nil) =
    simplifile.write_bits(
      layout.beam(updated.layout, wrong_foreign.0),
      wrong_foreign.1,
    )
  let assert Ok(repaired) = build.build(directory)
  assert !repaired.reused
  assert repaired.compiled_foreign == []
  assert simplifile.read_bits(layout.beam(repaired.layout, old_foreign.0))
    == Ok(old_foreign.1)
  assert support.execute(repaired.directory, "pooka@app@main", []) == Ok("42\n")
}

pub fn foreign_beam_resources_invalidate_a_reusable_build_test() {
  use directory <- support.with_directory("incremental_foreign_resources")
  setup(directory)
  let resource = directory <> "/resource.txt"
  let erlang_path =
    resource |> string.replace("\\", "\\\\") |> string.replace("\"", "\\\"")
  support.write(resource, "original")
  support.write(
    directory <> "/ffi/resource_helper.erl",
    "-module(resource_helper).\n-export([answer/0]).\n-external_resource(\""
      <> erlang_path
      <> "\").\nanswer() -> 42.\n",
  )
  let assert Ok(_) = build.build(directory)
  let assert Ok(cached) = build.build(directory)
  assert cached.reused

  support.write(resource, "changed")
  let assert Ok(rebuilt) = build.build(directory)
  assert !rebuilt.reused
  assert rebuilt.compiled_foreign == ["resource_helper"]
}

// Cache data is an optimization rather than authority. Missing artifacts or
// an unreadable record must fall back to rebuilding from source.
pub fn cache_corruption_and_missing_outputs_fall_back_to_a_safe_build_test() {
  use directory <- support.with_directory("incremental_corruption")
  setup(directory)
  let assert Ok(first) = build.build(directory)
  let cache = filepath.join(first.layout.artifacts, "build.cache")
  support.write(cache, "not a build stamp")
  let assert Ok(second) = build.build(directory)
  assert !second.reused
  assert second.compiled == []
  let assert Ok(third) = build.build(directory)
  assert third.reused
  support.write(third.layout.application, "invalid OTP application")
  let assert Ok(repaired) = build.build(directory)
  assert !repaired.reused
  assert support.execute(repaired.directory, "pooka@app@main", []) == Ok("42\n")
  let assert Ok(Nil) =
    simplifile.delete_file(layout.beam(repaired.layout, "pooka@app@main"))
  let assert Ok(missing) = build.build(directory)
  assert missing.compiled == ["pooka@app@main"]
}

pub fn a_missing_beam_restores_cached_expression_types_before_lowering_test() {
  use directory <- support.with_directory("incremental_cached_expression_types")
  setup(directory)
  support.write(
    directory <> "/src/main.pooka",
    "module main\nmain() { echo (\"bird\" + \"song\") }\n",
  )
  let assert Ok(first) = build.build(directory)
  let module = "pooka@app@main"
  let target = layout.beam(first.layout, module)
  let assert Ok(expected) = simplifile.read_bits(target)
  let assert Ok(Nil) = simplifile.delete_file(target)
  let assert Ok(rebuilt) = build.build(directory)
  assert rebuilt.compiled == [module]
  assert simplifile.read_bits(target) == Ok(expected)
}

pub fn corrupted_runtime_beams_are_repaired_without_recompiling_source_test() {
  use directory <- support.with_directory("incremental_runtime_repair")
  setup(directory)
  let assert Ok(first) = build.build(directory)
  let name = "pooka@app@@runtime"
  let path = layout.beam(first.layout, name)
  let hash_path = filepath.join(first.layout.artifacts, name <> ".beam.hash")
  let assert Ok(original) = simplifile.read_bits(path)
  let assert Ok(checksum) = simplifile.read_bits(hash_path)

  support.write(path, "not a BEAM")
  let assert Ok(repaired) = build.build(directory)
  assert !repaired.reused
  assert repaired.compiled == []
  assert simplifile.read_bits(path) == Ok(original)

  support.write(hash_path, "incorrect checksum")
  let assert Ok(repaired) = build.build(directory)
  assert !repaired.reused
  assert repaired.compiled == []
  assert simplifile.read_bits(hash_path) == Ok(checksum)
  assert support.execute(repaired.directory, "pooka@app@main", []) == Ok("42\n")
}

// The last successful stamp belongs to the last successful artifacts. A
// failed build cannot advance one side of that pair.
pub fn failures_do_not_replace_a_successful_build_stamp_test() {
  use directory <- support.with_directory("incremental_failure")
  setup(directory)
  let assert Ok(first) = build.build(directory)
  let cache = filepath.join(first.layout.artifacts, "build.cache")
  let assert Ok(before) = simplifile.read_bits(cache)
  support.write(
    directory <> "/src/main.pooka",
    "module main\nmain() { echo missing() }\n",
  )
  let assert Error(_) = build.build(directory)
  assert simplifile.read_bits(cache) == Ok(before)
  setup(directory)
  let assert Ok(restored) = build.build(directory)
  assert restored.reused
}

pub fn dependency_changes_invalidate_the_graph_and_removed_modules_are_pruned_test() {
  use directory <- support.with_directory("incremental_dependency")
  setup(directory <> "/app")
  support.write(
    directory <> "/app/pooka.toml",
    "name = \"app\"\nversion = \"0.1.0\"\n[dependencies]\nlibrary = { path = \"../library\" }\n",
  )
  support.write(
    directory <> "/library/pooka.toml",
    "name = \"library\"\nversion = \"0.1.0\"\n",
  )
  support.write(
    directory <> "/library/src/library.pooka",
    "module library\nanswer() { 41 }\n",
  )
  support.write(
    directory <> "/app/src/main.pooka",
    "module main\nimport library\nmain() { echo library.answer() }\n",
  )
  let assert Ok(first) = build.build(directory <> "/app")
  let assert Ok(second) = build.build(directory <> "/app")
  assert second.reused
  support.write(
    directory <> "/library/src/library.pooka",
    "module library\nanswer() { 42 }\n",
  )
  let assert Ok(changed) = build.build(directory <> "/app")
  assert changed.compiled == ["pooka@library@library"]
  assert support.execute(changed.directory, "pooka@app@main", []) == Ok("42\n")
  support.write(
    directory <> "/app/pooka.toml",
    "name = \"app\"\nversion = \"0.2.0\"\n",
  )
  support.write(
    directory <> "/app/src/main.pooka",
    "module main\nmain() { echo 43 }\n",
  )
  let assert Ok(removed) = build.build(directory <> "/app")
  assert !removed.reused
  assert simplifile.is_directory(
      filepath.directory_name(first.layout.package) <> "/library",
    )
    == Ok(False)
  let assert Ok(resource) = simplifile.read(removed.layout.application)
  assert string.contains(resource, "0.2.0")
  assert support.execute(removed.directory, "pooka@app@main", []) == Ok("43\n")
}

pub fn native_gleam_caches_restore_interfaces_for_changed_dependants_test() {
  use directory <- support.with_directory("incremental_native_interfaces")
  setup(directory <> "/app")
  support.write(
    directory <> "/app/pooka.toml",
    "name = \"app\"\nversion = \"0.1.0\"\n[dependencies]\nmiddle = { path = \"../middle\" }\n",
  )
  support.write(
    directory <> "/base/gleam.toml",
    "name = \"base\"\nversion = \"0.1.0\"\n",
  )
  support.write(directory <> "/base/src/base.gleam", "pub fn answer() { 41 }\n")
  support.write(
    directory <> "/middle/gleam.toml",
    "name = \"middle\"\nversion = \"0.1.0\"\n[dependencies]\nbase = { path = \"../base\" }\n",
  )
  support.write(
    directory <> "/middle/src/middle.gleam",
    "import base\npub fn answer() { base.answer() }\n",
  )
  support.write(
    directory <> "/app/src/main.pooka",
    "module main\nexternal Middle from erlang \"middle\" { answer() -> Int }\nmain() { echo Middle.answer() }\n",
  )
  let assert Ok(first) = build.build(directory <> "/app")
  assert list.contains(first.compiled_foreign, "base")
  assert list.contains(first.compiled_foreign, "middle")
  let assert Ok(warm) = build.build(directory <> "/app")
  assert warm.reused
  support.write(
    directory <> "/app/src/extra.pooka",
    "module extra\nanswer() { 1 }\n",
  )
  let assert Ok(root_change) = build.build(directory <> "/app")
  assert root_change.compiled_foreign == []
  support.write(
    directory <> "/middle/src/middle.gleam",
    "import base\npub fn answer() { base.answer() + 1 }\n",
  )
  let assert Ok(middle_change) = build.build(directory <> "/app")
  assert !list.contains(middle_change.compiled_foreign, "base")
  assert list.contains(middle_change.compiled_foreign, "middle")
  assert support.execute(middle_change.directory, "pooka@app@main", [])
    == Ok("42\n")
  support.write(directory <> "/base/src/base.gleam", "pub fn answer() { 42 }\n")
  let assert Ok(base_change) = build.build(directory <> "/app")
  assert list.contains(base_change.compiled_foreign, "base")
  assert list.contains(base_change.compiled_foreign, "middle")
  assert support.execute(base_change.directory, "pooka@app@main", [])
    == Ok("43\n")
  let assert Ok(entries) = simplifile.read_directory(base_change.layout.target)
  assert !list.any(entries, string.starts_with(_, ".pooka-native"))
}

// Being a readable BEAM file does not prove it is the compiler's expected
// output. Content changes must invalidate the artifact even when the format
// is valid.
pub fn a_valid_but_replaced_pooka_beam_is_recompiled_test() {
  use directory <- support.with_directory("incremental_replaced_module")
  setup(directory)
  let assert Ok(original) = build.build(directory)
  support.write(
    directory <> "/src/main.pooka",
    "module main\nmain() { echo 99 }\n",
  )
  let assert Ok(changed) = build.build(directory)
  let assert Ok(wrong) =
    simplifile.read_bits(layout.beam(changed.layout, "pooka@app@main"))
  setup(directory)
  let assert Ok(restored) = build.build(directory)
  assert support.execute(restored.directory, "pooka@app@main", []) == Ok("42\n")
  let assert Ok(Nil) =
    simplifile.write_bits(layout.beam(original.layout, "pooka@app@main"), wrong)
  let assert Ok(repaired) = build.build(directory)
  assert repaired.compiled == ["pooka@app@main"]
  assert support.execute(repaired.directory, "pooka@app@main", []) == Ok("42\n")
}

pub fn production_stamps_ignore_development_tests_but_keep_test_discovery_fresh_test() {
  use directory <- support.with_directory("incremental_test_discovery")
  setup(directory)
  let assert Ok(_) = build.build_production(directory)
  support.write(
    directory <> "/test/example.spec.pooka",
    "module example_test\ntest \"one\" { assert True }\n",
  )
  let assert Ok(production) = build.build_production(directory)
  assert production.reused
  let assert Ok(dev) = build.build_tests(directory)
  assert list.length(dev.tests) == 1
  support.write(
    directory <> "/test/example.spec.pooka",
    "module example_test\ntest \"one\" { assert True }\ntest \"two\" { assert True }\n",
  )
  let assert Ok(added) = build.build_tests(directory)
  assert !added.reused
  assert list.length(added.tests) == 2
  let assert Ok(Nil) =
    simplifile.delete_file(directory <> "/test/example.spec.pooka")
  let assert Ok(removed) = build.build_tests(directory)
  assert removed.tests == []
  assert !list.any(removed.modules, string.contains(_, "$test"))
  let assert Ok(prod_again) = build.build_production(directory)
  assert prod_again.reused
}

@external(erlang, "shipment_test_ffi", "run_cli")
fn run_cli(arguments: List(String), directory: String) -> #(Int, String)

// Run another VM so an in-memory cache cannot explain the reuse. The
// persisted stamp must contain enough information to make the same decision.
pub fn successful_stamps_are_reused_across_fresh_cli_processes_test() {
  use directory <- support.with_directory("incremental_fresh_vm")
  setup(directory)
  support.write(
    directory <> "/src/main.pooka",
    "module main\n_unused() { Nil }\nmain() { echo 42 }\n",
  )
  let first = run_cli(["build"], directory)
  assert first.0 == 0
  assert string.contains(first.1, "warning: unused private declaration")
  let cache = directory <> "/build/dev/erlang/app/_pooka_artefacts/build.cache"
  let assert Ok(before) = simplifile.read_bits(cache)
  let second = run_cli(["build"], directory)
  assert second.0 == 0
  assert string.contains(second.1, "warning: unused private declaration")

  assert simplifile.read_bits(cache) == Ok(before)
}

pub fn compact_build_report_keeps_cached_command_metadata_test() {
  use directory <- support.with_directory("incremental_compact_report")
  setup(directory)
  support.write(
    directory <> "/src/tool.pooka",
    "module tool\nvalue() { 19 }\nmain() { echo { value() } }\n",
  )
  support.write(
    directory <> "/test/main.spec.pooka",
    "module main_test\ntest \"a test\" { assert 1 == 1 }\n",
  )
  let assert Ok(first) = build.build(directory)
  let assert Ok(cached) = build.build(directory)
  assert cached.reused
  assert cached.tests == first.tests
  assert list.all(cached.checked.files, fn(file) { file.lexed.tokens == [] })
  let outcome =
    support.cli_main(["run", "-m", "tool"], command.plain(directory))
  assert outcome.status == 0
  assert outcome.stdout == "19\n"
}

import birdie
import gleam/bool
import gleam/int

fn summary(label: String, report: build.Report) -> String {
  label
  <> ": reused="
  <> bool.to_string(report.reused)
  <> "; rebuilt=["
  <> string.join(report.compiled, ", ")
  <> "]; foreign=["
  <> string.join(report.compiled_foreign, ", ")
  <> "]; tests="
  <> int.to_string(list.length(report.tests))
  <> "\n"
}

pub fn incremental_rebuild_decisions_snapshot_test() {
  use directory <- support.with_directory("incremental_decisions")
  setup(directory)
  let assert Ok(cold) = build.build(directory)
  let assert Ok(warm) = build.build(directory)
  support.write(
    directory <> "/src/main.pooka",
    "module main\nmain() { echo 43 }\n",
  )
  let assert Ok(changed) = build.build(directory)
  let assert Ok(reused) = build.build(directory)
  birdie.snap(
    summary("cold", cold)
      <> summary("unchanged", warm)
      <> summary("body changed", changed)
      <> summary("unchanged again", reused),
    "incremental rebuild decisions",
  )
}

@external(erlang, "incremental_test_ffi", "with_environment")
fn with_environment(name: String, value: String, run: fn() -> a) -> a

@external(erlang, "incremental_test_ffi", "executable")
fn executable(path: String) -> Nil

pub fn compiler_options_invalidate_whole_build_and_equal_forms_test() {
  use directory <- support.with_directory("incremental_compiler_options")
  setup(directory)
  let assert Ok(_) = build.build(directory)
  with_environment("ERL_COMPILER_OPTIONS", "[debug_info]", fn() {
    let assert Ok(changed) = build.build(directory)
    assert !changed.reused
    assert changed.compiled == ["pooka@app@main"]
    let assert Ok(warm) = build.build(directory)
    assert warm.reused
  })
  let assert Ok(restored) = build.build(directory)
  assert !restored.reused
  assert restored.compiled == ["pooka@app@main"]
}

pub fn compiler_executable_content_invalidates_stamps_test() {
  use directory <- support.with_directory("incremental_executable")
  setup(directory)

  let program = directory <> "/bin/gleam"
  support.write(program, "#!/bin/sh\nexit 0\n")
  executable(program)
  use <- with_environment(
    "PATH",
    directory <> "/bin:/usr/bin:/bin:/opt/homebrew/bin",
  )
  let assert Ok(_) = build.build(directory)
  let assert Ok(warm) = build.build(directory)
  assert warm.reused
  support.write(program, "#!/bin/sh\nexit 1\n")
  let assert Ok(changed) = build.build(directory)
  assert !changed.reused
  assert changed.compiled == []
  let assert Ok(warm_again) = build.build(directory)
  assert warm_again.reused
}

pub fn cached_build_logs_do_not_claim_to_recompile_modules_test() {
  use directory <- support.with_directory("incremental_logging")
  setup(directory)
  let env = command.plain(directory)
  let cold = support.cli_main(["build"], env)
  assert cold.status == 0
  assert string.contains(cold.stderr, "Compiled 1 module in ")
  let warm = support.cli_main(["build"], env)
  assert warm.status == 0
  assert !string.contains(warm.stderr, "Compiling")
  assert string.contains(warm.stderr, "Compiled in ")
  assert !string.contains(warm.stderr, "1 module")
}

@external(erlang, "pooka_incremental_ffi", "enclosing_archive")
fn enclosing_archive(path: String) -> Result(String, Nil)

// An installed compiler is a flat escript archive, so its modules report paths
// such as `.../bin/pooka/pooka_incremental_ffi.beam`. The escript itself must
// be found and fingerprinted; otherwise a rebuilt compiler with an unchanged
// version number would leave build stamps valid.
pub fn installed_compiler_escript_is_part_of_the_build_identity_test() {
  use directory <- support.with_directory("incremental_escript_identity")
  support.write(directory <> "/bin/pooka", "#!/usr/bin/env escript\n")
  assert enclosing_archive(directory <> "/bin/pooka")
    == Ok(directory <> "/bin/pooka")
  assert enclosing_archive(directory <> "/bin/pooka/nested/module")
    == Ok(directory <> "/bin/pooka")
  assert enclosing_archive(directory <> "/bin") == Error(Nil)
}

@external(erlang, "pooka_incremental_ffi", "fingerprinted_environment")
fn fingerprinted_environment(
  entries: List(String),
  conservative: Bool,
) -> List(String)

pub fn unrelated_environment_changes_do_not_recompile_ordinary_packages_test() {
  use directory <- support.with_directory("incremental_unrelated_environment")
  setup(directory)
  let assert Ok(first) = build.build(directory)
  let original = binaries(first)
  list.each(["POOKA_UNRELATED_EXAMPLE", "HEX_API_KEY", "EDITOR"], fn(name) {
    with_environment(name, "unrelated-test-value", fn() {
      let assert Ok(warm) = build.build(directory)
      assert warm.reused
      assert warm.compiled == []
      assert binaries(warm) == original
    })
  })
}

pub fn compiler_environment_contract_preserves_flags_and_opaque_inputs_test() {
  let inputs = [
    "PATH=/tools",
    "ERL_COMPILER_OPTIONS=[debug_info]",
    "EDITOR=zed",
    "CUSTOM_SETTING=one",
    "SHLVL=2",
  ]
  assert fingerprinted_environment(inputs, False)
    == ["ERL_COMPILER_OPTIONS=[debug_info]", "PATH=/tools"]
  assert fingerprinted_environment(inputs, True)
    == [
      "CUSTOM_SETTING=one",
      "EDITOR=zed",
      "ERL_COMPILER_OPTIONS=[debug_info]",
      "PATH=/tools",
    ]
  assert fingerprinted_environment(
      ["Path=C:/tools", "SystemRoot=C:/Windows"],
      False,
    )
    == ["Path=C:/tools", "SystemRoot=C:/Windows"]
  assert fingerprinted_environment(["CUSTOM_SETTING=one"], True)
    != fingerprinted_environment(["CUSTOM_SETTING=two"], True)
}

pub fn custom_native_commands_and_rebar_scripts_keep_environment_invalidation_test() {
  use directory <- support.with_directory("incremental_opaque_environment")
  setup(directory)
  let assert Ok(loaded) = project.load(directory)
  support.write(directory <> "/rebar.config.script", "CONFIG.\n")
  let native_project =
    project.Project(..loaded, natives: [
      native_component.NativeComponent("sample", "make", None),
    ])
  let script_project =
    project.Project(..loaded, kind: dependency.Beam("app", ["rebar3"]))
  list.each([native_project, script_project], fn(owner) {
    let graph = package.Graph(owner, [owner])
    let assert Ok(before) = stamp.snapshot(graph, "dev")
    with_environment("CUSTOM_BUILD_INPUT", "changed", fn() {
      let assert Ok(after) = stamp.snapshot(graph, "dev")
      assert before != after
    })
  })
}
