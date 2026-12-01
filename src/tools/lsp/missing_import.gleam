//// Suggest visible modules for unresolved names in editor diagnostics.

// SPDX-License-Identifier: Apache-2.0

import builder/check
import compiler/compiler
import compiler/lexer/token
import compiler/parser/ast
import diagnostics/diagnostic.{type Diagnostic}
import filepath
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/package
import utilities/location

pub fn add_suggestions(
  report: check.Report,
  diagnostics: List(Diagnostic),
) -> List(Diagnostic) {
  let project = report.project
  let files =
    report.files
    |> list.flat_map(fn(file) {
      let path = check.display_path(report, file.path)
      case filepath.is_absolute(path) {
        True -> [#(path, file)]
        False -> [#(path, file), #(filepath.join(project.root, path), file)]
      }
    })
    |> dict.from_list
  let visible = [
    project.name,
    ..list.map(
      list.append(project.dependencies, project.dev_dependencies),
      fn(dependency) { dependency.name },
    )
  ]
  let modules =
    list.filter_map(report.files, fn(file) {
      use identity <- result.try(compiler.expected_module_path(file.path))
      let #(owner, name) = package.module_owner(identity, project.name)
      case name != "main" && list.contains(visible, owner) {
        True -> Ok(#(name, file))
        False -> Error(Nil)
      }
    })
  list.map(diagnostics, fn(value) {
    case value.id {
      "analysis.unknown_name" | "analysis.unknown_type" -> {
        let suggested = suggest(value, files, modules, project.name)
        result.unwrap(suggested, value)
      }
      _ -> value
    }
  })
}

fn suggest(
  value: Diagnostic,
  files: dict.Dict(String, compiler.Checked),
  modules: List(#(String, compiler.Checked)),
  owner: String,
) {
  use label <- result.try(
    list.find(value.labels, fn(label) { label.importance == diagnostic.Primary }),
  )
  let path = label.location.path
  use file <- result.try(dict.get(files, path))
  use _ <- result.try(case package.owner(file.path, owner) == owner {
    True -> Ok(Nil)
    False -> Error(Nil)
  })
  use lexeme <- result.try(
    list.find(file.lexed.tokens, fn(lexeme) {
      lexeme.span == label.location.span
    }),
  )
  use name <- result.try(case lexeme.token {
    token.Name(name) | token.UpperName(name) -> Ok(name)
    _ -> Error(Nil)
  })
  use #(at, before, after) <- result.try(insertion(file))
  let imports = file.parsed.module.imports
  let candidates =
    modules
    |> list.filter(fn(module) {
      let #(module_path, target) = module
      let imported =
        list.any(imports, fn(existing) {
          string.join(existing.module.segments, "/") == module_path
          || import_alias(existing) == list.last(string.split(module_path, "/"))
        })
      !imported
      && target.path != file.path
      && target.lexed.errors == []
      && target.parsed.errors == []
      && !string.starts_with(name, "_")
      && list.count(modules, fn(other) { other.0 == module_path }) == 1
      && list.any(target.parsed.module.declarations, fn(declaration) {
        let type_export = case declaration {
          ast.ClassDeclaration(_)
          | ast.EnumDeclaration(_)
          | ast.InterfaceDeclaration(_)
          | ast.ActorDeclaration(_) -> True
          _ -> False
        }
        let matches = case ast.declaration_name(declaration) {
          Ok(export) -> export.name == name
          Error(_) -> False
        }
        matches && { value.id != "analysis.unknown_type" || type_export }
      })
    })
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  Ok(
    list.fold(candidates, value, fn(value, module) {
      let line = "import " <> module.0 <> ".{" <> name <> "}"
      diagnostic.fix(
        value,
        location.new(path, location.point(at)),
        before <> line <> after,
        "Add " <> line,
        diagnostic.Suggested,
      )
    }),
  )
}

fn import_alias(imported: ast.Import) -> Result(String, Nil) {
  case imported.alias {
    Some(alias) -> Ok(alias.name)
    None -> list.last(imported.module.segments)
  }
}

fn insertion(file: compiler.Checked) {
  use end <- result.try(case list.last(file.parsed.module.imports) {
    Ok(imported) -> Ok(imported.span.end.byte_offset)
    Error(_) ->
      case file.parsed.module.header {
        Some(header) -> Ok(header.span.end.byte_offset)
        None -> Error(Nil)
      }
  })
  let source = file.source
  let rest = location.slice(source, end, string.byte_size(source))
  let newline = case string.contains(source, "\r\n") {
    True -> "\r\n"
    False -> "\n"
  }
  // Start after the line break so an inline import comment stays with its import.
  case string.split_once(rest, "\n") {
    Ok(#(line, _)) ->
      Ok(#(
        location.locate(source, end + string.byte_size(line) + 1),
        "",
        newline,
      ))
    Error(_) ->
      Ok(#(location.locate(source, string.byte_size(source)), newline, newline))
  }
}
