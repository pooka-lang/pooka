//// Ask the type checker what it learned from the syntax.
////
//// Bridge checked source modules to inference reports and convert unsupported
//// cases into diagnostics. Preserve the originating path when a lower layer
//// reports a problem.
////
//// ```text
//// parsed module + imported interfaces -> inferred signatures
//// ```

// SPDX-License-Identifier: Apache-2.0

import builder/check
import builder/type_cache
import compiler/analysis/module
import compiler/compiler
import compiler/typesystem/infer
import compiler/typesystem/module_infer
import compiler/typesystem/nominal
import compiler/typesystem/scheme
import compiler/typesystem/unify
import diagnostics/diagnostic.{type Diagnostic}
import filepath
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/project_error.{type ProjectError}
import utilities/location

pub type TypedModule {
  TypedModule(
    identity: String,
    path: String,
    inferred: module_infer.Module,
    expression_key: Result(BitArray, Nil),
    materialize: fn() -> Result(module_infer.Module, infer.Unsupported),
  )
}

pub type Report {
  Report(
    checked: check.Report,
    modules: List(TypedModule),
    diagnostics: List(Diagnostic),
    checked_modules: List(String),
  )
}

pub type PreviewError {
  ProjectFailed(ProjectError)
  InvalidProgram(check.Report)
  UnsupportedSource(path: String, feature: infer.Unsupported)
}

type Role {
  Production
  TestClient
}

type ImportMetadata {
  ImportMetadata(
    state: unify.State,
    interface: List(String),
    declarations: Dict(String, scheme.Scheme),
    namespaces: Dict(String, Dict(String, scheme.Scheme)),
  )
}

type Progress {
  Progress(
    available: Dict(String, TypedModule),
    import_metadata: Dict(String, ImportMetadata),
    modules: List(TypedModule),
    state: unify.State,
    diagnostics: List(Diagnostic),
    cache: String,
    checked_modules: List(String),
    for_build: Bool,
    source_texts: Dict(String, String),
    writer: type_cache.Writer,
    // Reuse reports remembered by this process instead of the disk cache.
    memory: Bool,
  )
}

pub fn preview(directory: String) -> Result(Report, PreviewError) {
  use checked <- result.try(
    check.check_project(directory) |> result.map_error(ProjectFailed),
  )
  preview_report(checked)
}

pub fn preview_report(checked: check.Report) -> Result(Report, PreviewError) {
  preview_cached(checked, False)
}

pub fn preview_build(checked: check.Report) -> Result(Report, PreviewError) {
  preview_cached(checked, True)
}

fn preview_cached(
  checked: check.Report,
  for_build: Bool,
) -> Result(Report, PreviewError) {
  preview_with_cache(
    checked,
    filepath.join(checked.project.root, "build/analysis"),
    False,
    False,
    for_build,
    False,
  )
}

/// Editor buffers must never populate the build's on-disk analysis cache.
pub fn preview_in_memory(
  checked: check.Report,
) -> Result(Report, PreviewError) {
  // Editor reports retain lints from intact buffers even when a neighbour
  // is still being typed and has structural errors.
  let files = list.map(checked.files, compiler.with_lints)
  preview_with_cache(
    check.Report(..checked, files:),
    "",
    True,
    False,
    False,
    False,
  )
}

/// Check editor buffers as `preview_in_memory` does, reusing each module's
/// report from this process's previous check when its source and the
/// interfaces it imports are unchanged. The language server's analysis worker
/// calls this after every edit, so an edit re-infers only the edited module
/// and the modules whose imports it changed. Nothing reaches the disk cache.
///
/// ```text
/// edit a body -> only that module is inferred again
/// edit a public signature -> that module and its importers
/// ```
pub fn preview_in_editor(
  checked: check.Report,
) -> Result(Report, PreviewError) {
  let files = list.map(checked.files, compiler.with_lints)
  preview_with_cache(
    check.Report(..checked, files:),
    "",
    True,
    False,
    False,
    True,
  )
}

pub fn definitions_in_memory(
  checked: check.Report,
) -> Result(Report, PreviewError) {
  preview_with_cache(checked, "", True, True, False, False)
}

fn preview_with_cache(
  checked: check.Report,
  cache: String,
  editor: Bool,
  track_members: Bool,
  for_build: Bool,
  memory: Bool,
) -> Result(Report, PreviewError) {
  let structural = check.diagnostics(checked)
  use Nil <- result.try(case !editor && diagnostic.has_errors(structural) {
    True -> Error(InvalidProgram(checked))
    False -> Ok(Nil)
  })
  // Skip broken modules and their importers during inference. Continue
  // checking independent modules rather than inventing missing types.
  let files = case editor {
    False -> checked.files
    True -> {
      let blocked =
        list.flat_map(structural, fn(item) {
          case item.severity {
            diagnostic.ErrorSeverity ->
              list.filter_map(item.labels, fn(label) {
                case label.importance {
                  diagnostic.Primary -> Ok(label.location.path)
                  diagnostic.Secondary -> Error(Nil)
                }
              })
            _ -> []
          }
        })
      list.filter(checked.files, fn(file) {
        !diagnostic.has_errors(file.diagnostics)
        && !list.contains(blocked, check.display_path(checked, file.path))
      })
    }
  }
  let sources =
    list.filter_map(files, fn(file) {
      compiler.expected_module_path(file.path)
      |> result.map(fn(identity) {
        module.SourceModule(identity, file.path, file.parsed.module)
      })
    })
  use ordered <- result.try(
    module.order(sources)
    |> result.map_error(fn(errors) {
      InvalidProgram(
        check.Report(
          ..checked,
          project_diagnostics: list.append(checked.project_diagnostics, errors),
        ),
      )
    }),
  )
  let state = unify.new()
  use writer <- type_cache.with_writer(cache, for_build)
  let source_texts = case cache, memory {
    "", False -> dict.new()
    _, _ ->
      dict.from_list(list.map(files, fn(file) { #(file.path, file.source) }))
  }
  let initial =
    Progress(
      dict.new(),
      dict.new(),
      [],
      state,
      check.diagnostics(checked),
      cache,
      [],
      for_build,
      source_texts,
      writer,
      memory,
    )
  use progress <- result.try(
    list.try_fold(ordered, initial, fn(progress, source) {
      infer_next(source, Production, progress, editor, track_members)
    }),
  )
  let tests =
    list.filter_map(files, fn(file) {
      case compiler.expected_module_path(file.path) {
        Ok(_) -> Error(Nil)
        Error(Nil) ->
          Ok(module.SourceModule(file.path, file.path, file.parsed.module))
      }
    })
  use progress <- result.try(
    list.try_fold(tests, progress, fn(progress, source) {
      infer_next(source, TestClient, progress, editor, track_members)
    }),
  )
  Ok(Report(
    checked,
    list.reverse(progress.modules),
    diagnostic.sort(check.display_diagnostics(checked, progress.diagnostics)),
    list.reverse(progress.checked_modules),
  ))
}

fn infer_next(
  source: module.SourceModule,
  role: Role,
  progress: Progress,
  editor: Bool,
  track_members: Bool,
) -> Result(Progress, PreviewError) {
  let blocked =
    editor
    && list.any(source.syntax.imports, fn(imported) {
      !dict.has_key(
        progress.available,
        string.join(imported.module.segments, "/"),
      )
    })
  case blocked {
    True -> Ok(progress)
    False -> {
      case infer_source(source, role, progress, track_members) {
        Error(UnsupportedSource(path, feature)) if editor ->
          Ok(
            Progress(..progress, diagnostics: [
              unsupported_diagnostic(path, feature),
              ..progress.diagnostics
            ]),
          )
        outcome -> outcome
      }
    }
  }
}

fn infer_source(
  source: module.SourceModule,
  role: Role,
  progress: Progress,
  track_members: Bool,
) -> Result(Progress, PreviewError) {
  let dependencies =
    source.syntax.imports
    |> list.filter_map(fn(imported) {
      dict.get(progress.available, string.join(imported.module.segments, "/"))
    })
  // Every importer observes the same dependency report during one traversal.
  // Compute its cache signature and reachable bindings on first use.
  let #(import_metadata, imports_metadata) =
    list.map_fold(dependencies, progress.import_metadata, fn(known, dep) {
      case dict.get(known, dep.identity) {
        Ok(metadata) -> #(known, #(dep.identity, metadata))
        Error(Nil) -> {
          let report = dep.inferred
          let metadata =
            ImportMetadata(
              unify.imported_bindings(report.state, fn() {
                captured_variables(report)
              }),
              case progress.cache, progress.memory {
                "", False -> []
                _, _ -> type_cache.interface(report)
              },
              report.functions
                |> list.filter(fn(value) {
                  !string.starts_with(value.name.name, "_")
                })
                |> list.map(fn(value) { #(value.name.name, value.scheme) })
                |> dict.from_list,
              report.externals
                |> list.filter(fn(value) {
                  !string.starts_with(value.name.name, "_")
                })
                |> list.map(fn(value) {
                  #(
                    value.name.name,
                    value.functions
                      |> list.map(fn(function) {
                        #(function.name.name, function.scheme)
                      })
                      |> dict.from_list,
                  )
                })
                |> dict.from_list,
            )
          #(
            dict.insert(known, dep.identity, metadata),
            #(dep.identity, metadata),
          )
        }
      }
    })
  let state =
    unify.module_state(
      source.identity,
      list.map(imports_metadata, fn(entry) { entry.1.state }),
    )
  let state = case track_members {
    True -> unify.track_members(state)
    False -> state
  }
  // Unsaved editor buffers are checked in memory. They cannot read or
  // populate disk caches, so avoid preparing disk keys for them.
  let key = case dict.get(progress.source_texts, source.path) {
    Error(Nil) -> None
    Ok(text) ->
      Some(type_cache.key(
        source,
        text,
        list.map(imports_metadata, fn(entry) { #(entry.0, entry.1.interface) }),
      ))
  }
  use environment <- result.try(imports(
    source,
    progress.available,
    import_metadata,
    state,
  ))
  let state =
    list.fold(source.syntax.imports, state, fn(state, imported) {
      let identity = string.join(imported.module.segments, "/")
      let alias = case imported.alias {
        Some(alias) -> alias.name
        None -> list.last(imported.module.segments) |> result.unwrap(identity)
      }
      let types =
        list.append(
          list.map(unify.classes_in(state, identity), fn(class) {
            #(class.module, class.source.name.name)
          }),
          list.map(unify.interfaces_in(state, identity), fn(interface) {
            #(interface.module, interface.source.name.name)
          }),
        )
        |> list.append(list.map(
          unify.enums_in(state, identity),
          nominal.enum_identity,
        ))
      list.fold(types, state, fn(state, type_) {
        case string.starts_with(type_.1, "_") {
          True -> state
          False -> {
            let state =
              unify.bind_type(state, source.path, alias, type_.1, type_)
            list.fold(imported.items, state, fn(state, item) {
              case item.name.name == type_.1 {
                False -> state
                True ->
                  unify.bind_type(
                    state,
                    source.path,
                    "",
                    case item.alias {
                      Some(alias) -> alias.name
                      None -> item.name.name
                    },
                    type_,
                  )
              }
            })
          }
        }
      })
    })
  let can_defer = progress.for_build && unify.can_defer_codegen(state)
  let cached = case key, progress.memory {
    Some(key), True ->
      type_cache.recall(source.path, key)
      |> result.map(fn(report) { #(report, None) })
    Some(key), False ->
      type_cache.load(progress.cache, source.identity, key, can_defer)
    None, _ -> Error(Nil)
  }
  let rebase = fn(cached: module_infer.Module) {
    module_infer.Module(
      ..cached,
      state: unify.rebase_module(
        cached.state,
        state,
        source.identity,
        source.path,
      ),
    )
  }
  let infer_source = fn() {
    module_infer.infer(source.syntax, environment, state, source.path)
  }
  use #(report, materialize) <- result.try(
    case cached {
      Ok(#(cached, deferred)) -> {
        let report = rebase(cached)
        let materialize = fn() {
          case deferred {
            None -> Ok(report)
            Some(#(bytes, _)) ->
              case type_cache.load_details(bytes) {
                Ok(full) ->
                  Ok(rebase(module_infer.Module(..cached, state: full)))
                Error(Nil) -> infer_source()
              }
          }
        }
        Ok(#(report, materialize))
      }
      Error(Nil) -> {
        use report <- result.map(infer_source())
        #(report, fn() { Ok(report) })
      }
    }
    |> result.map_error(UnsupportedSource(source.path, _)),
  )

  let expression_key = case cached, progress.for_build {
    Ok(#(_, Some(#(_, expression_key)))), _ -> Ok(expression_key)
    _, True ->
      unify.codegen_expressions(report.state, source.path)
      |> result.map(expression_digest)
    _, False -> Error(Nil)
  }
  case key, cached, diagnostic.has_errors(report.diagnostics) {
    // Remember the report as the disk cache would save it, rebased away from
    // this traversal's imports so a later check can rebase it onto its own.
    Some(key), Error(Nil), False if progress.memory ->
      type_cache.remember(
        source.path,
        key,
        module_infer.Module(
          ..report,
          state: unify.rebase_module(
            report.state,
            unify.new(),
            source.identity,
            source.path,
          ),
        ),
      )
    Some(key), Error(Nil), False -> {
      // A cache hit rebases the saved local inference onto the current
      // imports. Keep only the state that survives that operation on disk.
      let identity = source.identity
      let path = source.path
      type_cache.enqueue(progress.writer, identity, key, fn() {
        let local =
          unify.rebase_module(report.state, unify.new(), identity, path)
        let full = module_infer.Module(..report, state: local)
        let trimmed = case can_defer, expression_key {
          True, Ok(expression_key) ->
            Some(#(
              module_infer.Module(
                ..full,
                state: unify.for_import_cache(local, fn() {
                  captured_variables(report)
                }),
              ),
              expression_key,
            ))
          _, _ -> None
        }
        #(full, trimmed)
      })
    }
    _, _, _ -> Nil
  }
  let typed =
    TypedModule(
      source.identity,
      source.path,
      report,
      expression_key,
      materialize,
    )
  let available = case role {
    Production -> dict.insert(progress.available, source.identity, typed)
    TestClient -> progress.available
  }
  Ok(Progress(
    available,
    import_metadata,
    [typed, ..progress.modules],
    report.state,
    list.append(progress.diagnostics, report.diagnostics),
    progress.cache,
    case cached {
      Ok(_) -> progress.checked_modules
      Error(_) -> [source.identity, ..progress.checked_modules]
    },
    progress.for_build,
    progress.source_texts,
    progress.writer,
    progress.memory,
  ))
}

fn captured_variables(report: module_infer.Module) {
  list.append(
    list.map(report.functions, fn(function) {
      scheme.captured_variables(function.scheme)
    }),
    list.flat_map(report.externals, fn(namespace) {
      list.map(namespace.functions, fn(function) {
        scheme.captured_variables(function.scheme)
      })
    }),
  )
}

fn imports(
  source: module.SourceModule,
  available: Dict(String, TypedModule),
  import_metadata: Dict(String, ImportMetadata),
  state: unify.State,
) -> Result(infer.Environment, PreviewError) {
  list.try_fold(source.syntax.imports, dict.new(), fn(environment, imported) {
    let identity = string.join(imported.module.segments, "/")

    use metadata <- result.try(
      dict.get(import_metadata, identity)
      |> result.map_error(fn(_) {
        UnsupportedSource(
          source.path,
          infer.Unsupported(
            imported.module.span,
            "unresolved module `" <> identity <> "`",
          ),
        )
      }),
    )
    let ImportMetadata(declarations:, namespaces:, ..) = metadata
    use alias <- result.try(case imported.alias {
      Some(alias) -> Ok(alias.name)
      None ->
        list.last(imported.module.segments)
        |> result.map_error(fn(_) {
          UnsupportedSource(
            source.path,
            infer.Unsupported(imported.span, "empty module path"),
          )
        })
    })
    let environment =
      dict.insert(
        environment,
        alias,
        infer.ModuleBinding(identity, declarations, namespaces),
      )
    list.try_fold(imported.items, environment, fn(environment, item) {
      let local = case item.alias {
        Some(alias) -> alias.name
        None -> item.name.name
      }
      use <- bool.lazy_guard(dict.has_key(namespaces, item.name.name), fn() {
        let functions =
          dict.get(namespaces, item.name.name) |> result.unwrap(dict.new())
        Ok(dict.insert(
          environment,
          local,
          infer.NamespaceBinding(local, functions),
        ))
      })
      let interface = case dict.get(available, identity) {
        Error(Nil) ->
          list.find(unify.interfaces_in(state, identity), fn(interface) {
            interface.source.name.name == item.name.name
            && !string.starts_with(item.name.name, "_")
          })
        Ok(target) ->
          list.find(
            unify.interfaces_in(target.inferred.state, identity),
            fn(interface) {
              interface.source.name.name == item.name.name
              && !string.starts_with(item.name.name, "_")
            },
          )
      }
      use <- bool.lazy_guard(result.is_ok(interface), fn() {
        let assert Ok(interface) = interface
        Ok(dict.insert(
          environment,
          local,
          infer.InterfaceBinding(#(interface.module, interface.source.name.name)),
        ))
      })
      let enum = case dict.get(available, identity) {
        Error(Nil) -> Error(Nil)
        Ok(target) ->
          list.find(unify.enums_in(target.inferred.state, identity), fn(enum) {
            enum.source.name.name == item.name.name
            && !string.starts_with(item.name.name, "_")
          })
      }
      use <- bool.lazy_guard(result.is_ok(enum), fn() {
        let assert Ok(enum) = enum
        Ok(dict.insert(
          environment,
          local,
          infer.EnumBinding(nominal.enum_identity(enum)),
        ))
      })
      let class = case dict.get(available, identity) {
        Error(Nil) -> Error(Nil)
        Ok(target) ->
          list.find(
            unify.classes_in(target.inferred.state, identity),
            fn(class) {
              class.source.name.name == item.name.name
              && !string.starts_with(item.name.name, "_")
            },
          )
      }
      use <- bool.lazy_guard(result.is_ok(class), fn() {
        let assert Ok(class) = class
        Ok(dict.insert(
          environment,
          local,
          infer.ClassBinding(#(class.module, class.source.name.name)),
        ))
      })
      use signature <- result.try(
        dict.get(declarations, item.name.name)
        |> result.map_error(fn(_) {
          UnsupportedSource(
            source.path,
            infer.Unsupported(
              item.span,
              "inferred public declaration `"
                <> identity
                <> "."
                <> item.name.name
                <> "`",
            ),
          )
        }),
      )
      Ok(dict.insert(
        environment,
        local,
        infer.Binding(signature, item.name.span),
      ))
    })
  })
}

pub fn check_diagnostics(checked: check.Report) -> List(Diagnostic) {
  let structural = check.diagnostics(checked)
  case diagnostic.has_errors(structural) {
    True -> structural
    False ->
      case preview_report(checked) {
        Ok(report) -> report.diagnostics
        Error(InvalidProgram(checked)) -> check.diagnostics(checked)
        Error(UnsupportedSource(path, feature)) ->
          list.append(structural, [unsupported_diagnostic(path, feature)])
          |> check.display_diagnostics(checked, _)
          |> diagnostic.sort
        Error(ProjectFailed(error)) -> [project_error.to_diagnostic(error)]
      }
  }
}

pub fn unsupported_diagnostic(
  path: String,
  feature: infer.Unsupported,
) -> Diagnostic {
  diagnostic.error("type.unsupported", "unsupported type-system feature")
  |> diagnostic.primary(location.new(path, feature.span), feature.feature)
  |> diagnostic.conclusion(
    "This program uses a feature outside the executable core.",
  )
}

@external(erlang, "pooka_incremental_ffi", "digest")
fn expression_digest(value: a) -> BitArray
