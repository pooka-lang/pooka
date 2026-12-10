//// Adapt the compiler's project reports to an offline editor session.

// SPDX-License-Identifier: Apache-2.0

import builder/check
import builder/infer
import diagnostics/diagnostic
import diagnostics/json
import filepath
import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import project/package
import project/project
import project/project_error
import tools/lsp/missing_import

pub fn workspace(path: String) -> Result(String, Nil) {
  project.find_root(filepath.directory_name(path))
  |> result.map_error(fn(_) { Nil })
}

pub fn diagnostics(root: String, sources: List(#(String, String))) -> String {
  let report = {
    use loaded <- result.try(project.load(root))
    // A package can be edited before its first download. Check the root
    // sources even when the offline dependency graph is incomplete.
    use graph <- result.try(case package.resolve_offline(loaded) {
      Error(project_error.DependencyProblem(_, detail)) as failure
      | Error(project_error.HexFetchFailed(_, detail)) as failure ->
        case string.contains(detail, "Run `pooka deps download`") {
          True -> Ok(package.Graph(loaded, [loaded]))
          False -> failure
        }
      resolved -> resolved
    })
    check.check_graph_with_overlays(graph, True, dict.from_list(sources), True)
  }
  let diagnostics = case report {
    Error(error) -> [project_error.to_diagnostic(error)]
    Ok(checked) ->
      case infer.preview_in_memory(checked) {
        Ok(report) -> report.diagnostics
        Error(infer.InvalidProgram(checked)) -> check.diagnostics(checked)
        Error(infer.UnsupportedSource(path, feature)) ->
          list.append(
            check.diagnostics(checked),
            check.display_diagnostics(checked, [
              infer.unsupported_diagnostic(path, feature),
            ]),
          )
        Error(infer.ProjectFailed(error)) -> [
          project_error.to_diagnostic(error),
        ]
      }
  }
  let diagnostics = case report {
    Ok(checked) -> missing_import.add_suggestions(checked, diagnostics)
    Error(_) -> diagnostics
  }
  json.render(diagnostics, diagnostic.Quiet)
}
