//// Open the reading room.
////
//// Generate public API pages and report their destination. Documentation failures
//// use the same project diagnostic channel as other commands.
////
//// `--check` builds and runs the complete programs shown in the README,
//// the documentation pages and doc comments instead of writing pages.
////
//// ```sh
//// pooka docs
//// pooka docs --check
//// ```

// SPDX-License-Identifier: Apache-2.0

import builder/check
import builder/doc_examples
import builder/docs
import cli/command.{type Environment, type Outcome, Info, Outcome}
import cli/commands/build as build_command
import cli/commands/new
import diagnostics/diagnostic
import diagnostics/render
import gleam/int
import gleam/list
import gleam/string
import project/project_error
import tools/logger
import utilities/colour
import utilities/text
import utilities/timer

pub const info =
  Info(
    name: "docs",
    arguments: "[--check]",
    summary: "Generate documentation or check its examples",
  )

pub fn run(arguments: List(String), environment: Environment) -> Outcome {
  case arguments {
    [] -> {
      let started = environment.clock()
      case docs.generate(environment.working_directory) {
        Error(error) -> build_command.failure(error, environment)
        Ok(report) ->
          Outcome(
            "Documentation written to build/dev/docs/"
              <> report.checked.project.name
              <> "/index.html\n",
            logger.activity(
              "Generating",
              report.checked.project.name <> " documentation",
              environment.stderr,
            )
              <> render.render_all(
              report.diagnostics,
              check.sources(report.checked),
              environment.stderr,
              diagnostic.Quiet,
            )
              <> logger.activity(
              "Generated",
              text.counted(report.modules, "module")
                <> " in "
                <> timer.format(environment.clock() - started),
              environment.stderr,
            ),
            0,
          )
      }
    }
    ["--check"] -> check_examples(environment)
    _ ->
      new.failure(
        project_error.UnexpectedArguments("docs", arguments),
        environment,
      )
  }
}

/// Build and run every complete program in the package's documentation.
/// Successful runs stay quiet; a failure names the file and line of the
/// example's opening fence.
fn check_examples(environment: Environment) -> Outcome {
  let started = environment.clock()
  let colour = environment.stderr == colour.Ansi
  case
    doc_examples.check(
      environment.working_directory,
      colour,
      doc_examples.default_timeout,
    )
  {
    Error(doc_examples.Unreadable(error)) ->
      build_command.failure(error, environment)
    Error(doc_examples.NotCompiled(error, examples)) -> {
      let failed = build_command.failure(error, environment)
      Outcome(
        ..failed,
        stderr: failed.stderr
          <> "\nThe examples are copied into "
          <> doc_examples.scratch
          <> "/:\n"
          <> string.concat(
            list.map(examples, fn(example) {
              "  " <> doc_examples.describe(example) <> "\n"
            }),
          ),
      )
    }
    Ok(report) -> {
      let checked = list.length(report.examples)
      let summary =
        logger.activity(
          "Checked",
          text.counted(checked, "example")
            <> " in "
            <> timer.format(environment.clock() - started),
          environment.stderr,
        )
      case report.failed, checked {
        [], 0 ->
          Outcome(
            "No complete examples found in " <> report.project <> ".\n",
            "",
            0,
          )
        [], _ ->
          Outcome(
            "Every example in " <> report.project <> " runs.\n",
            summary,
            0,
          )
        failed, _ ->
          Outcome(
            "",
            summary
              <> string.concat(
              list.map(failed, fn(failure) {
                "error: the example at "
                <> failure.example.origin
                <> ":"
                <> int.to_string(failure.example.line)
                <> " did not finish\n"
                <> failure.detail
                <> "\n"
              }),
            ),
            1,
          )
      }
    }
  }
}
