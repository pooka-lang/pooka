//// Try the recipes before the cookbook goes out.
////
//// `pooka docs --check` finds the complete programs in a package's README,
//// documentation pages and doc comments, builds them against the package and
//// runs them. A failure must name the file and line the reader would fix.

import builder/doc_examples.{Example}
import cli/cli
import cli/command
import gleam/list
import gleam/string
import pooka
import simplifile
import support

fn library(directory: String) {
  support.write(
    directory <> "/pooka.toml",
    "name = \"recipes\"\nversion = \"1.0.0\"\n\n[[documentation.pages]]\ntitle = \"Guide\"\npath = \"guide.html\"\nsource = \"docs/guide.md\"\n",
  )
  support.write(
    directory <> "/src/recipes.pooka",
    "//// Count things.\n////\n//// ```pooka\n//// module main\n////\n//// import recipes\n////\n//// main() {\n////   let assert 3 = recipes.add(1, 2)\n//// }\n//// ```\nmodule recipes\n\n/// Add two numbers.\n///\n/// ```pooka\n/// recipes.add(1, 2)\n/// ```\nadd(a: Int, b: Int) -> Int { a + b }\n",
  )
}

fn readme(directory: String, body: String) {
  support.write(
    directory <> "/README.md",
    "# Recipes\n\n```pooka\n" <> body <> "\n```\n",
  )
}

fn guide(directory: String, text: String) {
  support.write(directory <> "/docs/guide.md", text)
}

// Prose snippets, other languages and opted-out blocks are not programs. A
// complete program keeps its line, and its module is renamed after where it
// was found.
pub fn markdown_blocks_with_a_module_and_main_are_examples_test() {
  let text =
    "# Title\n\n```pooka\nadd(1, 2)\n```\n\n```sh\npooka run\n```\n\n```pooka\nmodule main\n\nmain() {\n  1\n}\n```\n\n```pooka ignore\nmodule main\nmain() { missing() }\n```\n\n~~~pooka,no_run\nmodule main\nmain() { 2 }\n~~~\n"
  assert doc_examples.markdown_examples("docs/guide.md", text)
    == [
      Example(
        "docs/guide.md",
        11,
        "module example_docs_guide_md_11\n\nmain() {\n  1\n}",
        "example_docs_guide_md_11",
        True,
      ),
      Example(
        "docs/guide.md",
        24,
        "module example_docs_guide_md_24\nmain() { 2 }",
        "example_docs_guide_md_24",
        False,
      ),
    ]
}

// Each run of comment lines is its own document. As in CommonMark, a fence
// left open runs to the end of its document, which here is the end of its
// comment: it can't swallow the code and comments that follow.
pub fn comment_runs_are_read_separately_test() {
  let source =
    "//// ```pooka\n//// module main\n//// main() { 1 }\nmodule tools\n\n/// ```pooka\n/// module main\n/// main() { 2 }\n/// ```\nrun() { 3 }\n"
  let assert [open, closed] =
    doc_examples.comment_examples("src/tools.pooka", source)
  assert open.line == 1
  assert open.source == "module example_src_tools_pooka_1\nmain() { 1 }"
  assert closed.line == 6
  assert closed.source == "module example_src_tools_pooka_6\nmain() { 2 }"
}

pub fn passing_examples_report_success_test() {
  use directory <- support.with_directory("doc_examples_pass")
  library(directory)
  readme(
    directory,
    "module main\n\nimport recipes\n\nmain() {\n  let assert 5 = recipes.add(2, 3)\n}",
  )
  guide(
    directory,
    "# Guide\n\n```pooka no_run\nmodule main\n\nmain() {\n  let assert 1 = 2\n}\n```\n",
  )
  let outcome =
    cli.main(["docs", "--check"], pooka.version, command.plain(directory))
  assert outcome.status == 0
  assert outcome.stdout == "Every example in recipes runs.\n"
  assert string.contains(outcome.stderr, "Checked 3 examples in ")
  // The README, the guide and the module doc each gave one program.
  let assert Ok(files) =
    simplifile.read_directory(directory <> "/build/doc-examples/src")
  assert list.sort(files, string.compare)
    == [
      "example_docs_guide_md_3.pooka",
      "example_readme_md_3.pooka",
      "example_src_recipes_pooka_3.pooka",
    ]
}

pub fn a_failing_example_names_its_file_and_line_test() {
  use directory <- support.with_directory("doc_examples_fail")
  library(directory)
  readme(
    directory,
    "module main\n\nimport recipes\n\nmain() {\n  let assert 4 = recipes.add(2, 3)\n}",
  )
  let outcome =
    cli.main(["docs", "--check"], pooka.version, command.plain(directory))
  assert outcome.status == 1
  assert string.contains(
    outcome.stderr,
    "error: the example at README.md:3 did not finish",
  )
  assert !string.contains(outcome.stderr, "src/recipes.pooka:3")
}

pub fn an_example_that_does_not_compile_is_traced_back_test() {
  use directory <- support.with_directory("doc_examples_compile")
  library(directory)
  readme(directory, "module main\n\nmain() {\n  recipes.missing()\n}")
  let outcome =
    cli.main(["docs", "--check"], pooka.version, command.plain(directory))
  assert outcome.status == 1
  assert string.contains(outcome.stderr, "src/example_readme_md_3.pooka")
  assert string.contains(
    outcome.stderr,
    "src/example_readme_md_3.pooka is the example at README.md:3",
  )
}

pub fn a_package_without_examples_says_so_test() {
  use directory <- support.with_directory("doc_examples_none")
  support.write(
    directory <> "/pooka.toml",
    "name = \"quiet\"\nversion = \"1.0.0\"\n",
  )
  support.write(directory <> "/src/quiet.pooka", "module quiet\nhush() { 0 }\n")
  let outcome =
    cli.main(["docs", "--check"], pooka.version, command.plain(directory))
  assert outcome.status == 0
  assert outcome.stdout == "No complete examples found in quiet.\n"
  assert cli.main(
      ["docs", "--check", "extra"],
      pooka.version,
      command.plain(directory),
    ).status
    == 1
}

// A program that never returns, such as one that starts a server, is stopped
// at the limit and reported with a hint, instead of holding the check open.
pub fn a_program_that_keeps_running_is_stopped_test() {
  use directory <- support.with_directory("doc_examples_timeout")
  library(directory)
  readme(
    directory,
    "module main\n\nmain() {\n  forever()\n}\n\nforever() {\n  forever()\n}",
  )
  let assert Ok(report) = doc_examples.check(directory, False, 1000)
  let assert [failed] = report.failed
  assert failed.example.origin == "README.md"
  assert string.contains(
    failed.detail,
    "Still running after 1 second, so it was stopped",
  )
  assert string.contains(failed.detail, "`pooka no_run`")
}
