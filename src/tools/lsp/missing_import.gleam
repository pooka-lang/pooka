//// Suggest visible modules for unresolved names in editor diagnostics.

// SPDX-License-Identifier: Apache-2.0

import builder/check
import compiler/analysis/resolve
import compiler/compiler
import compiler/lexer/token
import compiler/parser/ast
import diagnostics/diagnostic.{type Diagnostic}
import filepath
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/package
import tools/lsp/unused_imports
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
      "analysis.unknown_name"
      | "analysis.unknown_type"
      | "analysis.unknown_module_qualifier"
      | "type.invalid_member_subject" -> {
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
  let qualified = qualified_member(file, lexeme)
  let repair_receiver = value.id == "type.invalid_member_subject"
  use _ <- result.try(case repair_receiver, qualified {
    False, _ -> Ok(Nil)
    True, Some(_) ->
      case
        resolve.editor_definition(
          file.parsed.module,
          file.path,
          lexeme.span.start.byte_offset,
        )
      {
        Ok(resolve.ImportTarget(resolve.SelectiveImport(_, _))) -> Ok(Nil)
        _ -> Error(Nil)
      }
    True, None -> Error(Nil)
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
      && case qualified {
        Some(member) ->
          list.last(string.split(module_path, "/")) == Ok(name)
          && exports(target, member, value.id == "analysis.unknown_type")
        None ->
          value.id != "analysis.unknown_module_qualifier"
          && exports(target, name, value.id == "analysis.unknown_type")
      }
    })
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  Ok(
    list.fold(candidates, value, fn(value, module) {
      let line =
        "import "
        <> module.0
        <> case qualified {
          Some(_) -> ""
          None -> ".{" <> name <> "}"
        }
      case repair_receiver {
        False ->
          diagnostic.fix(
            value,
            location.new(path, location.point(at)),
            before <> line <> after,
            "Add " <> line,
            diagnostic.Suggested,
          )
        True ->
          repair_import(
            value,
            path,
            file,
            at,
            before <> line <> after,
            line,
            name,
            module.1,
          )
      }
    }),
  )
}

// Free the natural module name while preserving reads of the old binding.
fn repair_import(
  value: Diagnostic,
  path: String,
  file: compiler.Checked,
  at: location.Position,
  import_text: String,
  title: String,
  name: String,
  provider: compiler.Checked,
) -> Diagnostic {
  let module = file.parsed.module
  let repair = {
    use item <- result.try(
      module.imports
      |> list.flat_map(fn(imported) { imported.items })
      |> list.find(fn(item) { item_binding(item).name == name }),
    )
    let references =
      resolve.editor_references(module, file.path)
      |> list.filter_map(fn(reference) {
        case reference {
          #(span, resolve.ImportTarget(resolve.SelectiveImport(binding, _)))
            if binding == name
          ->
            case
              list.find(file.lexed.tokens, fn(lexeme) { lexeme.span == span })
            {
              Ok(lexeme) ->
                case qualified_member(file, lexeme) {
                  Some(member) if member != "" ->
                    case exports(provider, member, False) {
                      True -> Error(Nil)
                      False -> Ok(span)
                    }
                  _ -> Ok(span)
                }
              Error(_) -> Ok(span)
            }
          _ -> Error(Nil)
        }
      })
    let start = item.span.start.byte_offset
    let insertion_edit = #(at.byte_offset, at.byte_offset, import_text)
    case references, unused_imports.edits(file.path, file.source, [start]) {
      [], [remove] -> Ok([remove, insertion_edit])
      _, _ -> {
        let names =
          list.filter_map(file.lexed.tokens, fn(lexeme) {
            case lexeme.token {
              token.Name(name) -> Ok(name)
              _ -> Error(Nil)
            }
          })
        let alias = available_alias(name <> "_value", names)
        let binding = item_binding(item).span
        let declaration = case item.alias {
          Some(_) -> #(
            binding.start.byte_offset,
            binding.end.byte_offset,
            alias,
          )
          None -> #(
            binding.end.byte_offset,
            binding.end.byte_offset,
            " as " <> alias,
          )
        }
        Ok([
          declaration,
          insertion_edit,
          ..list.map(references, fn(span) {
            #(span.start.byte_offset, span.end.byte_offset, alias)
          })
        ])
      }
    }
  }
  case repair {
    Error(_) -> value
    Ok(edits) -> {
      let edits =
        list.sort(edits, fn(left, right) { int.compare(left.0, right.0) })
      let assert [first, ..] = edits
      let #(end, text) =
        list.fold(edits, #(first.0, ""), fn(acc, edit) {
          #(
            edit.1,
            acc.1 <> location.slice(file.source, acc.0, edit.0) <> edit.2,
          )
        })
      diagnostic.fix(
        value,
        location.new(path, location.span(file.source, first.0, end)),
        text,
        "Add " <> title,
        diagnostic.Suggested,
      )
    }
  }
}

fn item_binding(item: ast.ImportedName) -> ast.Name {
  case item.alias {
    Some(alias) -> alias
    None -> item.name
  }
}

fn available_alias(candidate: String, names: List(String)) -> String {
  case list.contains(names, candidate) {
    True -> available_alias(candidate <> "_", names)
    False -> candidate
  }
}

// A missing qualifier is a module name. Only offer modules that provide
// the member actually used after the dot.
fn qualified_member(
  file: compiler.Checked,
  qualifier: token.Lexeme,
) -> Option(String) {
  case list.drop_while(file.lexed.tokens, fn(lexeme) { lexeme != qualifier }) {
    [
      _,
      token.Lexeme(token: token.Dot, ..),
      token.Lexeme(token: token.Name(name), ..),
      ..
    ]
    | [
        _,
        token.Lexeme(token: token.Dot, ..),
        token.Lexeme(token: token.UpperName(name), ..),
        ..
      ] -> Some(name)
    _ -> None
  }
}

fn exports(file: compiler.Checked, name: String, type_only: Bool) -> Bool {
  !string.starts_with(name, "_")
  && list.any(file.parsed.module.declarations, fn(declaration) {
    let type_export = case declaration {
      ast.ClassDeclaration(_)
      | ast.EnumDeclaration(_)
      | ast.InterfaceDeclaration(_)
      | ast.ActorDeclaration(_) -> True
      _ -> False
    }
    { !type_only || type_export }
    && case ast.declaration_name(declaration) {
      Ok(export) -> export.name == name
      Error(_) -> False
    }
  })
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
