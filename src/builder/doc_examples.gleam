//// Try every recipe before printing the cookbook.
////
//// Find the complete programs a package shows in its README, its documentation
//// pages and its doc comments, then build and run each one against the package.
//// A fenced `pooka` block counts when it declares a module and a `main()`;
//// anything else is prose and stays unchecked. Two words after `pooka` change
//// that: `pooka ignore` skips a block, and `pooka no_run` builds it without
//// running it.
////
//// ```text
//// README.md + [documentation] pages + //// and /// comments
////   -> build/doc-examples/ -> build once -> run each main()
//// ```

// SPDX-License-Identifier: Apache-2.0

import builder/build
import compiler/codegen/beam
import compiler/codegen/erlang
import filepath
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import project/dependency
import project/project
import project/project_error
import simplifile
import utilities/text

/// One runnable program found in the documentation. `line` is the line of the
/// opening fence in `origin`, counted from 1.
pub type Example {
  Example(origin: String, line: Int, source: String, module: String, run: Bool)
}

/// A program that built but did not finish cleanly.
pub type Failed {
  Failed(example: Example, detail: String)
}

pub type Report {
  Report(project: String, examples: List(Example), failed: List(Failed))
}

pub type Problem {
  /// The project could not be read, or the scratch project could not be
  /// written.
  Unreadable(build.Failure)
  /// The examples did not compile. The examples are listed so their scratch
  /// file names can be traced back to the documentation.
  NotCompiled(build.Failure, List(Example))
}

/// Where the scratch project lives, relative to the package root.
pub const scratch = "build/doc-examples"

/// How long `pooka docs --check` lets an example run, in milliseconds.
pub const default_timeout = 10_000

/// Find, build and run every example in the package at `directory`, stopping
/// any that run longer than `timeout` milliseconds.
///
/// ```sh
/// pooka docs --check
/// ```
pub fn check(
  directory: String,
  colour: Bool,
  timeout: Int,
) -> Result(Report, Problem) {
  use loaded <- result.try(
    {
      use root <- result.try(project.find_root(directory))
      project.load(root)
    }
    |> result.map_error(unreadable),
  )
  use examples <- result.try(collect(loaded) |> result.map_error(unreadable))
  case examples {
    [] -> Ok(Report(loaded.name, [], []))
    _ -> {
      let root = filepath.join(loaded.root, scratch)
      use Nil <- result.try(
        write_scratch(loaded, root, examples) |> result.map_error(unreadable),
      )
      use report <- result.try(
        build.build(root)
        |> result.map_error(NotCompiled(_, examples)),
      )
      let directory =
        filepath.join(report.layout.target, scratch_name(loaded) <> "/ebin")
      let failed =
        list.filter_map(examples, fn(example) {
          let module = erlang.module_name(scratch_name(loaded), example.module)
          case example.run {
            False -> Error(Nil)
            True ->
              case beam.execute_within(directory, module, [], colour, timeout) {
                Ok(_) -> Error(Nil)
                Error(beam.Exited(output)) ->
                  Ok(Failed(example, string.trim(output)))
                Error(beam.TimedOut(output)) ->
                  Ok(Failed(
                    example,
                    string.trim(
                      output
                      <> "\nStill running after "
                      <> text.counted(timeout / 1000, "second")
                      <> ", so it was stopped. Mark a program that runs until stopped, such as a server, `pooka no_run`.",
                    ),
                  ))
              }
          }
        })
      Ok(Report(loaded.name, examples, failed))
    }
  }
}

/// Gather the examples in reading order: the README, then the configured
/// pages, then the package's own modules in path order.
pub fn collect(
  loaded: project.Project,
) -> Result(List(Example), project_error.ProjectError) {
  let readme =
    ["README.md", "readme.md", "Readme.md"]
    |> list.find_map(fn(name) {
      simplifile.read(filepath.join(loaded.root, name))
      |> result.map(fn(text) { #(name, text) })
    })
  let readme = case readme {
    Ok(#(name, text)) -> markdown_examples(name, text)
    Error(Nil) -> []
  }
  let pages =
    loaded.config.pages
    |> list.flat_map(fn(page) {
      case simplifile.read(filepath.join(loaded.root, page.source)) {
        Ok(text) -> markdown_examples(page.source, text)
        Error(_) -> []
      }
    })
  use files <- result.try(project.production_source_files(loaded))
  let comments =
    files
    |> list.map(fn(file) { file.path })
    |> list.sort(string.compare)
    |> list.flat_map(fn(path) {
      case simplifile.read(filepath.join(loaded.root, path)) {
        Ok(text) -> comment_examples(path, text)
        Error(_) -> []
      }
    })
  Ok(list.flatten([readme, pages, comments]))
}

/// Read fenced blocks from a Markdown file.
///
/// ```gleam
/// markdown_examples("README.md", "```pooka\nmodule main\nmain() { 1 }\n```\n")
/// // [Example("README.md", 1, "module main\nmain() { 1 }", "example_readme_md_1", True)]
/// ```
pub fn markdown_examples(origin: String, text: String) -> List(Example) {
  text
  |> string.split("\n")
  |> list.index_map(fn(line, index) { #(index + 1, line) })
  |> fences(origin, _)
}

/// Read fenced blocks from the `////` and `///` comments of a Pooka source
/// file. Each run of comment lines is read as its own Markdown document, so a
/// fence can't run on into the code below it.
pub fn comment_examples(origin: String, text: String) -> List(Example) {
  text
  |> string.split("\n")
  |> list.index_map(fn(line, index) { #(index + 1, line) })
  |> comment_runs([], [])
  |> list.flat_map(fences(origin, _))
}

fn comment_runs(
  lines: List(#(Int, String)),
  run: List(#(Int, String)),
  runs: List(List(#(Int, String))),
) -> List(List(#(Int, String))) {
  case lines {
    [] -> list.reverse(close_run(run, runs))
    [#(number, line), ..rest] ->
      case comment_text(string.trim_start(line)) {
        Ok(text) -> comment_runs(rest, [#(number, text), ..run], runs)
        Error(Nil) -> comment_runs(rest, [], close_run(run, runs))
      }
  }
}

fn close_run(
  run: List(#(Int, String)),
  runs: List(List(#(Int, String))),
) -> List(List(#(Int, String))) {
  case run {
    [] -> runs
    _ -> [list.reverse(run), ..runs]
  }
}

fn comment_text(line: String) -> Result(String, Nil) {
  let body = case line {
    "////" <> rest -> Ok(rest)
    "///" <> rest -> Ok(rest)
    _ -> Error(Nil)
  }
  use body <- result.map(body)
  case body {
    " " <> rest -> rest
    _ -> body
  }
}

fn fences(origin: String, lines: List(#(Int, String))) -> List(Example) {
  fences_loop(origin, lines, [])
}

fn fences_loop(
  origin: String,
  lines: List(#(Int, String)),
  found: List(Example),
) -> List(Example) {
  case lines {
    [] -> list.reverse(found)
    [#(number, line), ..rest] ->
      case opening(string.trim_start(line)) {
        Error(Nil) -> fences_loop(origin, rest, found)
        Ok(#(marker, info)) -> {
          let #(body, after) =
            list.split_while(rest, fn(entry) {
              !string.starts_with(string.trim_start(entry.1), marker)
            })
          let found = case runnable(info, body) {
            True -> [
              example(origin, number, body, !list.contains(info, "no_run")),
              ..found
            ]
            False -> found
          }
          fences_loop(origin, list.drop(after, 1), found)
        }
      }
  }
}

/// An opening fence gives its marker, so the closing fence can match it, and
/// the words of its info string. Words may be separated by spaces or commas,
/// as in `pooka no_run` or `pooka,ignore`.
fn opening(line: String) -> Result(#(String, List(String)), Nil) {
  let marker = case line {
    "```" <> _ -> Ok("```")
    "~~~" <> _ -> Ok("~~~")
    _ -> Error(Nil)
  }
  use marker <- result.map(marker)
  let info =
    line
    |> string.drop_start(string.length(marker))
    |> string.replace(",", " ")
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
  #(marker, info)
}

fn runnable(info: List(String), body: List(#(Int, String))) -> Bool {
  list.first(info) == Ok("pooka")
  && !list.contains(info, "ignore")
  && list.any(body, fn(entry) { string.starts_with(entry.1, "module ") })
  && list.any(body, fn(entry) { string.starts_with(entry.1, "main(") })
}

fn example(
  origin: String,
  line: Int,
  body: List(#(Int, String)),
  run: Bool,
) -> Example {
  let module = module_name(origin, line)
  let #(_, lines) =
    list.map_fold(body, False, fn(renamed, entry) {
      case renamed, string.starts_with(entry.1, "module ") {
        False, True -> #(True, "module " <> module)
        _, _ -> #(renamed, entry.1)
      }
    })
  Example(origin, line, string.join(lines, "\n"), module, run)
}

/// Name an example's scratch module after where it was found, so a compiler
/// diagnostic in `example_readme_md_12` points back to line 12 of the README.
pub fn module_name(origin: String, line: Int) -> String {
  let slug =
    origin
    |> string.lowercase
    |> string.to_graphemes
    |> list.map(fn(character) {
      case is_word(character) {
        True -> character
        False -> "_"
      }
    })
    |> string.concat
  "example_" <> slug <> "_" <> int.to_string(line)
}

fn is_word(character: String) -> Bool {
  case character {
    "a"
    | "b"
    | "c"
    | "d"
    | "e"
    | "f"
    | "g"
    | "h"
    | "i"
    | "j"
    | "k"
    | "l"
    | "m" -> True
    "n"
    | "o"
    | "p"
    | "q"
    | "r"
    | "s"
    | "t"
    | "u"
    | "v"
    | "w"
    | "x"
    | "y"
    | "z" -> True
    "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" -> True
    _ -> False
  }
}

fn scratch_name(loaded: project.Project) -> String {
  loaded.name <> "_doc_examples"
}

/// Write a project that depends on the package and on everything the package
/// depends on, so an example may import whatever the package's own code can.
fn write_scratch(
  loaded: project.Project,
  root: String,
  examples: List(Example),
) -> Result(Nil, project_error.ProjectError) {
  let source = filepath.join(root, "src")
  let failed = fn(path) {
    fn(error) {
      project_error.FileSystemFailed(project_error.WritingFile, path, error)
    }
  }
  let _ = simplifile.delete(source)
  use Nil <- result.try(
    simplifile.create_directory_all(source) |> result.map_error(failed(source)),
  )
  let manifest = filepath.join(root, "pooka.toml")
  use Nil <- result.try(
    simplifile.write(manifest, manifest_text(loaded))
    |> result.map_error(failed(manifest)),
  )
  list.try_each(examples, fn(example) {
    let path = filepath.join(source, example.module <> ".pooka")
    simplifile.write(path, example.source <> "\n")
    |> result.map_error(failed(path))
  })
}

fn manifest_text(loaded: project.Project) -> String {
  let own = dependency.Local(loaded.name, loaded.root)
  string.concat([
    "name = \"",
    scratch_name(loaded),
    "\"\nversion = \"0.0.0\"\n\n[dependencies]\n",
    [own, ..loaded.dependencies]
      |> list.map(entry(loaded.root, _))
      |> string.concat,
    "\n[dev-dependencies]\n",
    loaded.dev_dependencies
      |> list.map(entry(loaded.root, _))
      |> string.concat,
  ])
}

fn entry(root: String, dependency: dependency.Dependency) -> String {
  case dependency {
    dependency.Hex(name, requirement, _) ->
      name <> " = " <> quote(requirement) <> "\n"
    dependency.Local(name, path) ->
      name <> " = { path = " <> quote(absolute(root, path)) <> " }\n"
    dependency.Git(name, url, "head") ->
      name <> " = { git = " <> quote(url) <> " }\n"
    dependency.Git(name, url, reference) ->
      case string.split_once(reference, ":") {
        Ok(#(key, value)) ->
          name
          <> " = { git = "
          <> quote(url)
          <> ", "
          <> key
          <> " = "
          <> quote(value)
          <> " }\n"
        Error(Nil) -> name <> " = { git = " <> quote(url) <> " }\n"
      }
  }
}

fn absolute(root: String, path: String) -> String {
  case filepath.is_absolute(path) {
    True -> path
    False -> filepath.join(root, path)
  }
}

fn quote(text: String) -> String {
  "\""
  <> text
  |> string.replace("\\", "\\\\")
  |> string.replace("\"", "\\\"")
  <> "\""
}

fn unreadable(error: project_error.ProjectError) -> Problem {
  Unreadable(build.Failure(Error(Nil), [project_error.to_diagnostic(error)]))
}

/// Say where a scratch module came from, for a reader who just saw a
/// diagnostic in it.
pub fn describe(example: Example) -> String {
  "src/"
  <> example.module
  <> ".pooka is the example at "
  <> example.origin
  <> ":"
  <> int.to_string(example.line)
}
