//// Generate an explicit constructor from the fields of a base class.

// SPDX-License-Identifier: Apache-2.0

import compiler/compiler
import compiler/parser/ast
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import utilities/location.{type Span}

/// Offer an insertion only at the class name or an uninitialized field.
pub fn edit(
  path: String,
  source: String,
  offset: Int,
) -> Result(#(Int, Int, String), Nil) {
  let checked = compiler.check_editor_source(path, source)
  use class <- result.try(
    list.find_map(checked.parsed.module.declarations, fn(declaration) {
      case declaration {
        ast.ClassDeclaration(ast.Class(superclass: None, ..) as class) -> {
          let selected =
            contains(class.name.span, offset)
            || list.any(class.members, fn(member) {
              case member {
                ast.FieldMember(ast.Field(value: None, ..) as field) ->
                  contains(field.span, offset)
                _ -> False
              }
            })
          case selected {
            True -> Ok(class)
            False -> Error(Nil)
          }
        }
        _ -> Error(Nil)
      }
    }),
  )
  use fields <- result.try(
    list.try_fold(class.members, [], fn(fields, member) {
      case member {
        ast.ConstructorMember(_) -> Error(Nil)
        ast.FieldMember(field) -> {
          let start = field.span.start.byte_offset
          let prefix = slice(source, start, field.name.span.start.byte_offset)
          // Concise class parameters also become fields in the AST.
          case
            string.starts_with(prefix, "let "),
            string.starts_with(prefix, "var ")
          {
            False, False -> Error(Nil)
            _, _ ->
              case field.value, field.annotation {
                Some(_), _ -> Ok(fields)
                None, Some(annotation) ->
                  Ok([
                    #(field.name.name, text(source, ast.type_span(annotation))),
                    ..fields
                  ])
                None, None -> Error(Nil)
              }
          }
        }
        _ -> Ok(fields)
      }
    }),
  )
  use _ <- result.try(case fields {
    [] -> Error(Nil)
    _ -> Ok(Nil)
  })
  let closing = class.span.end.byte_offset - 1
  use _ <- result.try(case slice(source, closing, closing + 1) {
    "}" -> Ok(Nil)
    _ -> Error(Nil)
  })
  let indent = line_prefix(source, class.span.start.byte_offset)
  let member_indent = indent <> "  "
  let newline = case string.contains(source, "\r\n") {
    True -> "\r\n"
    False -> "\n"
  }
  let fields = list.reverse(fields)
  let parameters =
    fields
    |> list.map(fn(field) { field.0 <> ": " <> field.1 })
    |> string.join(", ")
  let assignments =
    fields
    |> list.map(fn(field) {
      member_indent <> "  self." <> field.0 <> " = " <> field.0
    })
    |> string.join(newline)
  let prefix = line_prefix(source, closing)
  let #(start, separation) = case string.trim(prefix) {
    "" -> #(closing - string.byte_size(prefix), newline)
    _ -> #(closing, newline <> newline)
  }
  Ok(#(
    start,
    closing,
    separation
      <> member_indent
      <> "new("
      <> parameters
      <> ") {"
      <> newline
      <> assignments
      <> newline
      <> member_indent
      <> "}"
      <> newline
      <> indent,
  ))
}

fn contains(span: Span, offset: Int) -> Bool {
  span.start.byte_offset <= offset && offset <= span.end.byte_offset
}

fn text(source: String, span: Span) -> String {
  slice(source, span.start.byte_offset, span.end.byte_offset)
}

fn slice(source: String, start: Int, end: Int) -> String {
  bit_array.slice(bit_array.from_string(source), start, end - start)
  |> result.try(bit_array.to_string)
  |> result.unwrap("")
}

fn line_prefix(source: String, at: Int) -> String {
  slice(source, 0, at)
  |> string.split("\n")
  |> list.last
  |> result.unwrap("")
}
