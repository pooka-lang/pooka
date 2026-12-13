//// Read the whole neighbourhood before judging one house.
////
//// Load the dependency graph, collect module exports and check sources in
//// dependency order. Reports retain source text so later diagnostics can point
//// back to the user's program.
////
//// ```text
//// library exports -> importing module -> checked package
//// ```

// SPDX-License-Identifier: Apache-2.0

import builder/nif
import builder/type_cache.{type Writer}
import compiler/analysis/module
import compiler/compiler.{type Checked}
import compiler/lexer/lexer
import compiler/parser/ast
import compiler/parser/parser
import diagnostics/diagnostic.{type Diagnostic}
import filepath
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import project/package
import project/project.{type Project}
import project/project_error.{type ProjectError}
import simplifile
import utilities/location

pub type Report {
  Report(
    project: Project,
    files: List(Checked),
    packages: List(Project),
    project_diagnostics: List(Diagnostic),
  )
}

/// Resolve and check a project, preserving reports and original source for
/// diagnostics.
///
/// ```sh
/// pooka check
/// ```
pub fn check_project(directory: String) -> Result(Report, ProjectError) {
  check_sources(directory, True)
}

/// Keep checking saved files when an independent declaration failed to parse.
pub fn check_project_recovering(
  directory: String,
) -> Result(Report, ProjectError) {
  use root <- result.try(project.find_root(directory))
  use loaded <- result.try(project.load(root))
  use graph <- result.try(package.resolve(loaded, True))
  use report <- result.try(check_graph_with_overlays(
    graph,
    True,
    dict.new(),
    False,
  ))
  // Valid sources use the ordinary check path without a second resolution pass.
  case
    list.any(report.files, fn(file) {
      file.lexed.errors != [] || file.parsed.errors != []
    })
  {
    True -> check_graph_with_overlays(graph, True, dict.new(), True)
    False -> Ok(report)
  }
}

/// Check the production view of a package rather than executing or compiling its
/// tests.
///
/// ```text
/// production sources + dependency interfaces -> checked project
/// ```
pub fn check_production(directory: String) -> Result(Report, ProjectError) {
  check_sources(directory, False)
}

fn check_sources(
  directory: String,
  include_tests: Bool,
) -> Result(Report, ProjectError) {
  check_with_overlays(directory, include_tests, dict.new())
}

pub fn with_sources(
  directory: String,
  sources: List(#(String, String)),
) -> Result(Report, ProjectError) {
  check_with_overlays(directory, True, dict.from_list(sources))
}

fn check_with_overlays(
  directory: String,
  include_tests: Bool,
  overlays: Dict(String, String),
) -> Result(Report, ProjectError) {
  use root <- result.try(project.find_root(directory))
  use loaded <- result.try(project.load(root))
  use graph <- result.try(package.resolve(loaded, include_tests))
  check_graph_with_overlays(graph, include_tests, overlays, False)
}

pub fn check_graph(
  graph: package.Graph,
  include_tests: Bool,
) -> Result(Report, ProjectError) {
  check_graph_from_snapshot(graph, include_tests, dict.new())
}

pub fn check_graph_from_snapshot(
  graph: package.Graph,
  include_tests: Bool,
  source_bytes: Dict(String, BitArray),
) -> Result(Report, ProjectError) {
  let mode = case include_tests {
    True -> "dev"
    False -> "prod"
  }
  let cache = filepath.join(graph.root.root, "build/structure/" <> mode)
  use writer <- type_cache.with_writer(cache, True)
  check_graph_sources(
    graph,
    include_tests,
    dict.new(),
    False,
    Some(#(cache, writer)),
    source_bytes,
  )
}

pub fn check_graph_with_overlays(
  graph: package.Graph,
  include_tests: Bool,
  overlays: Dict(String, String),
  editor: Bool,
) -> Result(Report, ProjectError) {
  check_graph_sources(graph, include_tests, overlays, editor, None, dict.new())
}

fn check_graph_sources(
  graph: package.Graph,
  include_tests: Bool,
  overlays: Dict(String, String),
  editor: Bool,
  cache: Option(#(String, Writer)),
  source_bytes: Dict(String, BitArray),
) -> Result(Report, ProjectError) {
  let loaded = graph.root
  use groups <- result.try(
    list.try_map(graph.packages, fn(owner) {
      let root = owner.name == loaded.name
      use sources <- result.try(case root && include_tests {
        True -> project.source_files(owner)
        False -> project.production_source_files(owner)
      })
      let extra =
        dict.keys(overlays)
        |> list.filter_map(fn(path) {
          case string.starts_with(path, owner.root <> "/") {
            False -> Error(Nil)
            True -> {
              let relative =
                string.drop_start(path, string.length(owner.root) + 1)
              case
                string.starts_with(relative, "src/"),
                string.ends_with(relative, ".pooka"),
                string.starts_with(relative, "test/"),
                string.ends_with(relative, ".spec.pooka"),
                root && include_tests
              {
                True, True, _, _, _ ->
                  Ok(project.SourceFile(relative, project.Production))
                _, _, True, True, True ->
                  Ok(project.SourceFile(relative, project.TestSource))
                _, _, _, _, _ -> Error(Nil)
              }
            }
          }
        })
      let sources =
        list.append(sources, extra)
        |> list.unique
        |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
      use files <- result.try(
        list.try_map(sources, fn(source) {
          check_file(
            owner,
            source,
            root && include_tests,
            case root {
              True -> source.path
              False -> package.source_path(owner.name, source.path)
            },
            overlays,
            editor,
            cache,
            source_bytes,
          )
        }),
      )
      Ok(#(owner, files))
    }),
  )
  let files = list.flat_map(groups, fn(group) { group.1 })
  let imported_errors =
    list.flat_map(groups, fn(group) {
      let owner = group.0
      let dependencies = case owner.name == loaded.name && include_tests {
        True -> list.append(owner.dependencies, owner.dev_dependencies)
        False -> owner.dependencies
      }
      let visible = [owner.name, ..list.map(dependencies, fn(dep) { dep.name })]
      // Read only the neighbours this package is allowed to visit.
      let visible_files =
        groups
        |> list.filter(fn(target) { list.contains(visible, target.0.name) })
        |> list.flat_map(fn(target) { target.1 })
        |> list.filter(fn(file) {
          case compiler.expected_module_path(file.path) {
            Ok(identity) ->
              package.module_owner(identity, loaded.name).1 != "main"
              || package.owner(file.path, loaded.name) == owner.name
            Error(_) -> True
          }
        })

      // A broken file still has an address. Remember it without treating
      // its unfinished syntax as a usable module.
      let failed_modules =
        visible_files
        |> list.filter(fn(file) {
          file.lexed.errors != [] || file.parsed.errors != []
        })
        |> list.filter_map(fn(file) {
          compiler.expected_module_path(file.path)
          |> result.map(fn(identity) {
            package.module_owner(identity, loaded.name).1
          })
        })
        |> set.from_list

      // Only successfully parsed modules may lend their declarations.
      let targets =
        visible_files
        |> list.filter(fn(file) {
          file.lexed.errors == [] && file.parsed.errors == []
        })
        |> list.filter_map(fn(file) {
          compiler.expected_module_path(file.path)
          |> result.map(fn(identity) {
            module.SourceModule(
              package.module_owner(identity, loaded.name).1,
              file.path,
              file.parsed.module,
            )
          })
        })

      let clients =
        list.map(
          list.filter(group.1, fn(file) {
            // Recovered import declarations are usable for editor diagnostics
            // even if an unrelated statement in the same file failed.
            editor || { file.lexed.errors == [] && file.parsed.errors == [] }
          }),
          fn(file) {
            module.SourceModule(file.path, file.path, file.parsed.module)
          },
        )
      module.check_imports(clients, targets, failed_modules)
    })

  let identities =
    list.filter_map(files, fn(file) {
      compiler.expected_module_path(file.path)
      |> result.map(fn(identity) {
        #(package.module_owner(identity, loaded.name).1, identity, file.path)
      })
    })
  let module_counts =
    list.fold(identities, dict.new(), fn(counts, item) {
      dict.insert(
        counts,
        item.0,
        result.unwrap(dict.get(counts, item.0), 0) + 1,
      )
    })
  let collisions =
    list.filter(identities, fn(item) {
      item.0 != "main" && result.unwrap(dict.get(module_counts, item.0), 0) > 1
    })
    |> list.map(fn(item) {
      diagnostic.error(
        "module.package_collision",
        "module is provided by multiple packages",
      )
      |> diagnostic.primary(
        location.new(item.2, utilities_span()),
        "Module `" <> item.0 <> "` has more than one package owner.",
      )
    })
  let module_names =
    identities
    |> list.filter(fn(item) { item.0 != "main" })
    |> list.map(fn(item) { #(item.0, item.1) })
    |> dict.from_list
  let package_mains =
    list.fold_right(identities, dict.new(), fn(found, item) {
      case item {
        #("main", identity, path) ->
          dict.insert(found, package.owner(path, loaded.name), identity)
        _ -> found
      }
    })
  let files =
    list.map(files, fn(file) {
      let syntax = file.parsed.module
      // Each package's entry point is private to that package. Never let the
      // last dependency named main steal an owner's local import.
      let owner = package.owner(file.path, loaded.name)
      let local_names = case dict.get(package_mains, owner) {
        Ok(identity) -> dict.insert(module_names, "main", identity)
        Error(Nil) -> module_names
      }
      let imports =
        list.map(syntax.imports, fn(imported) {
          let raw = string.join(imported.module.segments, "/")
          case dict.get(local_names, raw) {
            Error(_) -> imported
            Ok(identity) ->
              ast.Import(
                ..imported,
                module: ast.ModulePath(
                  ..imported.module,
                  segments: string.split(identity, "/"),
                ),
              )
          }
        })
      compiler.Checked(
        ..file,
        parsed: parser.Output(
          ..file.parsed,
          module: ast.Module(..syntax, imports: imports),
        ),
      )
    })
  let modules =
    list.filter_map(files, fn(file) {
      case
        compiler.expected_module_path(file.path),
        file.lexed.errors,
        file.parsed.errors
      {
        Ok(identity), [], [] ->
          Ok(module.SourceModule(identity, file.path, file.parsed.module))
        _, _, _ -> Error(Nil)
      }
    })
  // Only an imported module can supply qualified members to name resolution.
  let imported_modules =
    files
    |> list.flat_map(fn(file) { file.parsed.module.imports })
    |> list.map(fn(imported) { string.join(imported.module.segments, "/") })
    |> set.from_list
  let exports =
    modules
    |> list.filter(fn(source) {
      set.contains(imported_modules, source.identity)
    })
    |> list.map(fn(source) {
      let names =
        source.syntax.declarations
        |> list.filter_map(ast.declaration_name)
        |> list.map(fn(value) { value.name })
        |> list.filter(fn(name) { !string.starts_with(name, "_") })
        |> set.from_list
      #(source.identity, names)
    })
    |> dict.from_list
  let files = list.map(files, compiler.with_exports(_, exports))
  let report =
    Report(
      project: loaded,
      files:,
      packages: list.filter(graph.packages, fn(p) { p.name != loaded.name }),
      project_diagnostics: list.append(
        module.check(modules),
        list.flatten([imported_errors, collisions, nif.check(groups)]),
      ),
    )
  Ok(case diagnostic.has_errors(diagnostics(report)) {
    True -> report
    False ->
      Report(..report, files: list.map(report.files, compiler.with_lints))
  })
}

fn check_file(
  project: Project,
  file: project.SourceFile,
  include_tests: Bool,
  source_path: String,
  overlays: Dict(String, String),
  editor: Bool,
  cache: Option(#(String, Writer)),
  source_bytes: Dict(String, BitArray),
) -> Result(Checked, ProjectError) {
  let absolute = filepath.join(project.root, file.path)
  use source <- result.try(
    case dict.get(overlays, absolute) {
      Ok(source) -> Ok(source)
      Error(_) ->
        case dict.get(source_bytes, absolute) {
          Ok(bytes) ->
            bit_array.to_string(bytes)
            |> result.map_error(fn(_) { simplifile.NotUtf8 })
          Error(Nil) -> simplifile.read(absolute)
        }
    }
    |> result.map_error(project_error.FileSystemFailed(
      project_error.ReadingFile,
      absolute,
      _,
    )),
  )
  Ok(case cache {
    None ->
      compiler.check_structure(
        source_path,
        source,
        include_tests,
        editor && include_tests,
      )
    Some(#(directory, writer)) ->
      check_build_source(directory, writer, source_path, source, include_tests)
  })
}

/// Build reports need a source's syntax and structural diagnostics. Resolution
/// still runs against the currently visible exports, and editors use real tokens.
fn check_build_source(
  cache: String,
  writer: Writer,
  path: String,
  source: String,
  include_tests: Bool,
) -> Checked {
  let key = structure_key(path, source, include_tests)
  case load_structure(cache, path, key) {
    Ok(#(syntax, diagnostics)) ->
      compiler.Checked(
        path:,
        source:,
        lexed: lexer.Lexed([], []),
        parsed: parser.Output(syntax, []),
        structural_diagnostics: diagnostics,
        uses: [],
        diagnostics:,
      )
    Error(Nil) -> {
      let checked = compiler.check_structure(path, source, include_tests, False)
      case checked.lexed.errors, checked.parsed.errors {
        [], [] ->
          save_structure(writer, path, key, #(
            checked.parsed.module,
            checked.structural_diagnostics,
          ))
        _, _ -> Nil
      }
      checked
    }
  }
}

@external(erlang, "pooka_analysis_cache_ffi", "structure_key")
fn structure_key(path: String, source: String, include_tests: Bool) -> BitArray

@external(erlang, "pooka_analysis_cache_ffi", "load_structure")
fn load_structure(
  directory: String,
  path: String,
  key: BitArray,
) -> Result(#(ast.Module, List(Diagnostic)), Nil)

@external(erlang, "pooka_analysis_cache_ffi", "enqueue_structure")
fn save_structure(
  writer: Writer,
  path: String,
  key: BitArray,
  checked: #(ast.Module, List(Diagnostic)),
) -> Nil

/// Check whether source or project diagnostics already prevent a build.
pub fn has_errors(report: Report) -> Bool {
  diagnostic.has_errors(report.project_diagnostics)
  || list.any(report.files, fn(file) { diagnostic.has_errors(file.diagnostics) })
}

pub fn diagnostics(report: Report) -> List(Diagnostic) {
  list.append(
    list.flat_map(report.files, fn(file) { file.diagnostics }),
    report.project_diagnostics,
  )
  |> suppress_unresolved_import_warnings(report, _)
  |> display_diagnostics(report, _)
  |> diagnostic.sort
}

// A missing module cannot establish which import bindings were available.
fn suppress_unresolved_import_warnings(
  report: Report,
  diagnostics: List(Diagnostic),
) -> List(Diagnostic) {
  let missing =
    report.project_diagnostics
    |> list.filter(fn(value) { value.id == "module.unknown" })
    |> list.flat_map(fn(value) {
      list.filter_map(value.labels, fn(label) {
        case label.importance {
          diagnostic.Primary -> Ok(label.location)
          diagnostic.Secondary -> Error(Nil)
        }
      })
    })
    |> set.from_list
  case set.is_empty(missing) {
    True -> diagnostics
    False -> {
      let unresolved =
        report.files
        |> list.flat_map(fn(file) {
          list.filter_map(file.parsed.module.imports, fn(imported) {
            let at = location.new(file.path, imported.module.span)
            case set.contains(missing, at) {
              True -> Ok(#(file.path, imported.span))
              False -> Error(Nil)
            }
          })
        })
        |> list.group(fn(entry) { entry.0 })
      list.filter(diagnostics, fn(value) {
        case value.id {
          "analysis.unused_import" | "analysis.unused_imported_name" ->
            !list.any(value.labels, fn(label) {
              let at = label.location
              let imports = dict.get(unresolved, at.path) |> result.unwrap([])
              list.any(imports, fn(entry) {
                entry.1.start.byte_offset <= at.span.start.byte_offset
                && entry.1.end.byte_offset >= at.span.end.byte_offset
              })
            })
          _ -> True
        }
      })
    }
  }
}

pub fn sources(report: Report) -> Dict(String, String) {
  report.files
  |> list.flat_map(fn(file) {
    [#(file.path, file.source), #(display_path(report, file.path), file.source)]
  })
  |> dict.from_list
}

fn utilities_span() -> location.Span {
  location.Span(location.start(), location.start())
}

pub fn display_path(report: Report, path: String) -> String {
  let name = package.owner(path, report.project.name)
  case
    list.find(report.packages, fn(p) { p.name == name }),
    compiler.expected_module_path(path)
  {
    Ok(owner), Ok(identity) ->
      filepath.join(
        owner.root,
        "src/"
          <> package.module_owner(identity, report.project.name).1
          <> ".pooka",
      )
    _, _ -> path
  }
}

pub fn display_diagnostics(
  report: Report,
  diagnostics: List(Diagnostic),
) -> List(Diagnostic) {
  list.map(diagnostics, fn(value) {
    diagnostic.Diagnostic(
      ..value,
      title: display_text(report, value.title),
      conclusion: display_text(report, value.conclusion),
      notes: list.map(value.notes, display_text(report, _)),
      suggestions: list.map(value.suggestions, display_text(report, _)),
      labels: list.map(value.labels, fn(label) {
        diagnostic.Label(
          ..label,
          message: display_text(report, label.message),
          location: location.new(
            display_path(report, label.location.path),
            label.location.span,
          ),
        )
      }),
      fixes: list.map(value.fixes, fn(fix) {
        diagnostic.Fix(
          ..fix,
          description: display_text(report, fix.description),
          location: location.new(
            display_path(report, fix.location.path),
            fix.location.span,
          ),
        )
      }),
    )
  })
}

/// Render dependency module identities using their public import paths.
pub fn display_text(report: Report, text: String) -> String {
  list.fold(report.packages, text, fn(text, owner) {
    string.replace(text, "$package/" <> owner.name <> "/", "")
  })
}
