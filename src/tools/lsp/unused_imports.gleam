//// Combine unused-import diagnostics into disjoint edits for one buffer.

// SPDX-License-Identifier: Apache-2.0

import compiler/compiler
import compiler/lexer/token
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn edits(
  path: String,
  source: String,
  unused: List(Int),
) -> List(#(Int, Int, String)) {
  let checked = compiler.check_editor_source(path, source)
  list.filter_map(checked.parsed.module.imports, fn(imported) {
    let start = imported.span.start.byte_offset
    let end = imported.span.end.byte_offset
    let kept =
      list.filter(imported.items, fn(item) {
        !list.contains(unused, item.span.start.byte_offset)
      })
    let commented =
      list.any(checked.lexed.tokens, fn(lexeme) {
        case lexeme.token {
          token.Comment(_) | token.DocComment(_) | token.ModuleComment(_) ->
            lexeme.span.start.byte_offset >= start
            && lexeme.span.end.byte_offset <= end
          _ -> False
        }
      })
    case commented, list.contains(unused, start), kept == imported.items {
      True, _, _ -> Error(Nil)
      False, True, _ -> Ok(#(start, end, ""))
      False, False, True -> Error(Nil)
      False, False, False -> {
        let path = "import " <> string.join(imported.module.segments, "/")
        let alias = case imported.alias {
          Some(alias) -> " as " <> alias.name
          None -> ""
        }
        let selection = case kept {
          [] -> ""
          _ ->
            ".{"
            <> string.join(
              list.map(kept, fn(item) {
                slice(
                  source,
                  item.span.start.byte_offset,
                  item.span.end.byte_offset,
                )
              }),
              ", ",
            )
            <> "}"
        }
        Ok(#(start, end, path <> selection <> alias))
      }
    }
  })
}

fn slice(source: String, start: Int, end: Int) -> String {
  bit_array.slice(bit_array.from_string(source), start, end - start)
  |> result.try(bit_array.to_string)
  |> result.unwrap("")
}
