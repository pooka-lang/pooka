//// Keep yesterday's type report in a labelled drawer.
////
//// Serialize reusable module interfaces and inference data behind a versioned
//// key. A cache miss asks the checker to work again; it must never become a type-
//// system assumption.
////
//// ```text
//// source key + imported interface keys -> cached type report
//// ```

// SPDX-License-Identifier: Apache-2.0

import compiler/analysis/module
import compiler/foreign_language
import compiler/typesystem/module_infer
import compiler/typesystem/monotype
import compiler/typesystem/nominal
import compiler/typesystem/unify
import gleam/int
import gleam/list
import gleam/string

pub fn interface(value: module_infer.Module) -> List(String) {
  let state = value.state
  list.flatten([
    value.functions
      |> list.filter(fn(f) { !string.starts_with(f.name.name, "_") })
      |> list.map(fn(f) {
        f.name.name <> ":" <> monotype.to_string(unify.apply(f.type_, state))
      }),
    value.externals
      |> list.flat_map(fn(e) {
        [
          "external:"
            <> e.name.name
            <> ":"
            <> foreign_language.name(e.language)
            <> ":"
            <> e.module,
          ..list.map(e.functions, fn(f) {
            f.name.name
            <> ":"
            <> monotype.to_string(unify.apply(f.type_, state))
          })
        ]
      }),
    unify.module_classes(state)
      |> list.sort(fn(a, b) {
        string.compare(
          a.module <> a.source.name.name,
          b.module <> b.source.name.name,
        )
      })
      |> list.flat_map(fn(c) {
        [
          "class:"
            <> c.module
            <> "."
            <> c.source.name.name
            <> ":"
            <> case c.actor {
            True -> "actor"
            False -> "class"
          },
          "parameters:" <> int.to_string(list.length(c.parameters)),
          "types:"
            <> monotype.to_string(
            monotype.TupleType(
              list.flatten([
                list.map(c.parameters, fn(p) { p.1 }),
                [c.constructor],
                case c.superclass {
                  Some(parent) -> parent.arguments
                  None -> []
                },
                list.map(c.fields, fn(f) { f.type_ }),
                list.map(c.methods, fn(m) { m.type_ }),
                c.interfaces,
              ]),
            )
            |> unify.apply(state),
          ),
          "super:"
            <> case c.superclass {
            None -> ""
            Some(parent) ->
              parent.identity.0
              <> "."
              <> parent.identity.1
              <> monotype.to_string(monotype.TupleType(parent.arguments))
          },
          ..list.append(
            list.map(c.fields, fn(f) {
              f.name.name
              <> ":"
              <> int.to_string(f.index)
              <> ":"
              <> f.owner.0
              <> "."
              <> f.owner.1
            }),
            list.append(
              c.behaviours,
              list.map(c.methods, fn(m) {
                m.name.name
                <> ":"
                <> m.owner.0
                <> "."
                <> m.owner.1
                <> ":"
                <> int.to_string(list.length(m.quantified))
              }),
            ),
          )
        ]
      }),
    unify.module_interfaces(state)
      |> list.sort(fn(a, b) {
        string.compare(
          a.module <> a.source.name.name,
          b.module <> b.source.name.name,
        )
      })
      |> list.flat_map(fn(i) {
        [
          "interface:" <> i.module <> "." <> i.source.name.name,
          "parameters:" <> int.to_string(list.length(i.parameters)),
          monotype.to_string(
            monotype.TupleType(list.append(
              list.map(i.parameters, fn(p) { p.1 }),
              list.map(i.methods, fn(m) { m.type_ }),
            ))
            |> unify.apply(state),
          ),
          ..list.map(i.methods, fn(m) {
            m.name.name <> ":" <> int.to_string(list.length(m.quantified))
          })
        ]
      }),

    unify.module_enums(state)
      |> list.sort(fn(a, b) {
        string.compare(
          a.module <> a.source.name.name,
          b.module <> b.source.name.name,
        )
      })
      |> list.map(fn(e) {
        "enum:"
        <> e.module
        <> "."
        <> e.source.name.name
        <> ":"
        <> string.join(nominal.variants(e), ",")
      }),
  ])
}

import gleam/option.{type Option, None, Some}

/// Hash source text instead of serializing ordinary declarations. Imports
/// can be rewritten by package resolution, so include their resolved form.
pub fn key(
  source: module.SourceModule,
  text: String,
  imports: List(#(String, List(String))),
) -> BitArray {
  case string.ends_with(source.path, ".spec.pooka") {
    // Production can filter out test declarations from identical source.
    True -> digest_key(source, imports)
    False ->
      digest_key(
        #(source.identity, source.path, text, source.syntax.imports),
        imports,
      )
  }
}

@external(erlang, "pooka_analysis_cache_ffi", "key")
fn digest_key(source: a, imports: List(#(String, List(String)))) -> BitArray

@external(erlang, "pooka_analysis_cache_ffi", "load")
pub fn load(
  directory: String,
  identity: String,
  key: BitArray,
  for_build: Bool,
) -> Result(#(module_infer.Module, Option(#(BitArray, BitArray))), Nil)

@external(erlang, "pooka_analysis_cache_ffi", "load_details")
pub fn load_details(details: BitArray) -> Result(unify.State, Nil)

pub type Writer

/// Keep cache I/O off the inference path during a build. The callback
/// finishes before leaving the scope, along with any pending writes.
@external(erlang, "pooka_analysis_cache_ffi", "with_writer")
pub fn with_writer(cache: String, for_build: Bool, run: fn(Writer) -> a) -> a

/// Prepare the saved report where it will be written. Build writers run the
/// callback in their worker. Interactive checks still save synchronously.
@external(erlang, "pooka_analysis_cache_ffi", "enqueue")
pub fn enqueue(
  writer: Writer,
  identity: String,
  key: BitArray,
  prepare: fn() ->
    #(module_infer.Module, Option(#(module_infer.Module, BitArray))),
) -> Nil

/// Keep an editor report in the calling process for the next check.
@external(erlang, "pooka_analysis_cache_ffi", "remember")
pub fn remember(path: String, key: BitArray, report: module_infer.Module) -> Nil

/// The report remembered for this path, if it was made under the same key.
@external(erlang, "pooka_analysis_cache_ffi", "recall")
pub fn recall(path: String, key: BitArray) -> Result(module_infer.Module, Nil)
