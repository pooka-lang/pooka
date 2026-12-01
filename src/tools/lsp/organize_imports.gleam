//// Sort the active document's import block without rewriting individual imports.

// SPDX-License-Identifier: Apache-2.0

import compiler/compiler
import compiler/lexer/token
import compiler/parser/ast
import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string

pub fn edit(path: String, source: String) -> Result(#(Int, Int, String), Nil) {
  let checked = compiler.check_editor_source(path, source)
  let imports = checked.parsed.module.imports
  use first <- result.try(list.first(imports))
  use last <- result.try(list.last(imports))
  let start = first.span.start.byte_offset
  let end = last.span.end.byte_offset
  let last_line = last.span.end.line
  let has_comments =
    list.any(checked.lexed.tokens, fn(lexeme) {
      case lexeme.token {
        token.Comment(_) | token.DocComment(_) | token.ModuleComment(_) ->
          lexeme.span.start.byte_offset >= start
          && lexeme.span.start.line <= last_line
        _ -> False
      }
    })
  case checked.parsed.errors, has_comments {
    [], False -> {
      let ordered =
        imports
        |> list.map(fn(imported: ast.Import) {
          #(
            string.join(imported.module.segments, "/"),
            slice(
              source,
              imported.span.start.byte_offset,
              imported.span.end.byte_offset,
            ),
          )
        })
        |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
        |> list.map(fn(item) { item.1 })
        |> list.unique
      let newline = case string.contains(source, "\r\n") {
        True -> "\r\n"
        False -> "\n"
      }
      let replacement = string.join(ordered, newline)
      case replacement == slice(source, start, end) {
        True -> Error(Nil)
        False -> Ok(#(start, end, replacement))
      }
    }
    _, _ -> Error(Nil)
  }
}

fn slice(source: String, start: Int, end: Int) -> String {
  bit_array.slice(bit_array.from_string(source), start, end - start)
  |> result.try(bit_array.to_string)
  |> result.unwrap("")
}
