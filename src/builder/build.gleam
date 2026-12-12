//// Bring the checked program to the workshop door.
////
//// Coordinate package checking, cached compilation, foreign modules and runtime
//// artifacts. Production and test builds share the pipeline but choose different
//// source sets.
////
//// ```text
//// pooka.toml + src/ -> check -> abstract forms -> BEAM
//// ```

// SPDX-License-Identifier: Apache-2.0

import builder/application
import builder/check
import builder/foreign
import builder/infer
import builder/layout
import builder/native
import builder/nif
import builder/runtime
import builder/stamp
import compiler/analysis/resolve
import compiler/codegen/beam
import compiler/codegen/erlang
import compiler/compiler
import compiler/lexer/lexer
import compiler/parser/ast
import compiler/parser/parser
import compiler/typesystem/monotype
import compiler/typesystem/typed_ast
import diagnostics/diagnostic.{type Diagnostic}
import filepath
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import project/dependency
import project/lockfile
import project/package
import project/project
import project/project_error
import project/project_name
import simplifile
import utilities/location.{type Span}

pub type Report {
  Report(
    // Keep command metadata and diagnostic source text in every build report.
    checked: check.Report,
    diagnostics: List(Diagnostic),
    directory: String,
    modules: List(String),
    entry: Result(String, Nil),
    tests: List(Test),
    layout: layout.Layout,
    compiled: List(String),
    reused: Bool,
    compiled_foreign: List(String),
    compiled_packages: List(String),
  )
}

pub type Test {
  Test(
    module: String,
    function: String,
    description: String,
    path: String,
    span: Span,
    skipped: Bool,
  )
}

pub type Failure {
  Failure(checked: Result(check.Report, Nil), diagnostics: List(Diagnostic))
}

type Artifact {
  Artifact(
    name: String,
    abstract: BitArray,
    binary: BitArray,
    compiled: Bool,
    tests: List(Test),
    codegen_key: Option(BitArray),
    generated: Bool,
  )
}

type ArtifactWork {
  ReusedArtifact(Artifact)
  CompileArtifact(fn() -> Result(ArtifactOutcome, Nil))
}

type ArtifactOutcome {
  CompiledArtifact(Artifact)
  LoweringFailure(List(Diagnostic))
  BeamFailure(path: String, detail: String)
}

/// Build the current development project and its dependencies through the shared
/// compilation pipeline.
///
/// ```sh
/// pooka build
/// ```
pub fn build(directory: String) -> Result(Report, Failure) {
  build_mode(directory, layout.Development, Whole)
}

/// Build what `pooka run -m <selector>` needs. A selector that names a
/// dependency, as a bare package name or as `package:module`, builds the
/// dependencies without the root project's own modules: a tool such as a code
/// generator must still run while the project it serves does not compile, and
/// it should not wait for that project to compile first. Any other selector
/// builds everything, as `build` does.
///
/// ```sh
/// pooka run -m lexie -- init
/// ```
pub fn build_entry(
  directory: String,
  selector: Option(String),
) -> Result(Report, Failure) {
  build_mode(directory, layout.Development, Entry(selector))
}

/// Does this `-m` selector name an entry point in one of the dependencies,
/// rather than in the root project? Only the two unambiguous spellings count;
/// a path such as `tool/main` could also be a root module, so it keeps the
/// full build and its ambiguity checks.
///
/// ```gleam
/// selects_dependency(Some("lexie"), "app", ["lexie", "tome"]) // True
/// selects_dependency(Some("lexie:main"), "app", ["lexie"]) // True
/// selects_dependency(Some("checker"), "app", ["lexie"]) // False
/// ```
pub fn selects_dependency(
  selector: Option(String),
  root: String,
  dependencies: List(String),
) -> Bool {
  case selector {
    None -> False
    Some(name) ->
      case string.split_once(name, ":") {
        Ok(#(owner, _)) -> owner != root && list.contains(dependencies, owner)
        Error(Nil) -> name != root && list.contains(dependencies, name)
      }
  }
}

/// Build a test-capable source set so test execution can share checked package
/// artifacts.
///
/// ```sh
/// pooka test
/// ```
pub fn build_tests(directory: String) -> Result(Report, Failure) {
  build_mode(directory, layout.Development, Whole)
}

/// Build the production source set used by exports without promoting test bodies
/// into the application.
///
/// ```sh
/// pooka export escript
/// ```
pub fn build_production(directory: String) -> Result(Report, Failure) {
  build_mode(directory, layout.Production, Whole)
}

/// What a build covers: everything, or what a selected entry point needs.
type Scope {
  Whole
  Entry(selector: Option(String))
}

fn build_mode(
  directory: String,
  mode: layout.Mode,
  scope: Scope,
) -> Result(Report, Failure) {
  use graph <- result.try(
    {
      use root <- result.try(project.find_root(directory))
      use loaded <- result.try(project.load(root))
      package.resolve(loaded, mode == layout.Development)
    }
    |> result.map_error(fn(error) {
      Failure(Error(Nil), [project_error.to_diagnostic(error)])
    }),
  )
  let include_root = case scope {
    Whole -> True
    Entry(selector) ->
      !selects_dependency(
        selector,
        graph.root.name,
        graph.packages
          |> list.filter(fn(p) { p.name != graph.root.name })
          |> list.map(fn(p) { p.name }),
      )
  }
  case include_root {
    True -> build_cached(graph, mode, "build.cache", True)
    // The dependencies alone, with a cache of their own: its key leaves out
    // the root's modules, so editing them never invalidates it.
    False ->
      build_cached(
        package.Graph(
          ..graph,
          packages: list.filter(graph.packages, fn(p) {
            p.name != graph.root.name
          }),
        ),
        mode,
        "entry.cache",
        False,
      )
  }
}

fn build_cached(
  graph: package.Graph,
  mode: layout.Mode,
  cache_name: String,
  include_root: Bool,
) -> Result(Report, Failure) {
  let inputs = stamp.snapshot_with_sources(graph, layout.mode_name(mode))
  let snapshot = result.map(inputs, fn(input) { input.0 })
  let paths = layout.erlang(graph.root.root, graph.root.name, mode)
  let packages =
    list.map(graph.packages, fn(p) {
      layout.erlang(graph.root.root, native.application(p), mode).package
    })
  let cache_path = filepath.join(paths.artifacts, cache_name)
  let cached = case snapshot {
    Ok(snapshot) -> read_cached(cache_path, snapshot.key, packages)
    Error(_) -> Error(Nil)
  }
  case cached {
    Ok(report) ->
      Ok(
        Report(
          ..report,
          compiled: [],
          reused: True,
          compiled_foreign: [],
          compiled_packages: [],
        ),
      )
    Error(_) -> {
      use report <- result.try(compile_project(
        graph,
        mode,
        snapshot,
        result.unwrap(result.map(inputs, fn(input) { input.1 }), dict.new()),
        include_root,
      ))

      let report = cache_view(report)
      case snapshot {
        Error(_) -> Ok(report)
        Ok(before) -> {
          // Inputs and outputs are independent once artifact staging finishes.
          use output <- beam.with_background(True, fn() {
            snapshot_outputs(packages)
          })
          case stamp.snapshot(graph, layout.mode_name(mode)), output() {
            Ok(after), Ok(outputs) if before == after -> {
              let _ = write_cached(cache_path, after.key, outputs, report)
              Ok(report)
            }
            _, _ -> Ok(report)
          }
        }
      }
    }
  }
}

/// Keep the subset consumed by commands after a successful build: diagnostic
/// source and spans, entry-point signatures, module names, external targets,
/// and resolved publication warnings. Inference has its own cache.
fn cache_view(report: Report) -> Report {
  let files =
    list.map(report.checked.files, fn(file) {
      let syntax = file.parsed.module
      let declarations =
        list.filter_map(syntax.declarations, fn(declaration) {
          case declaration {
            ast.FunctionDeclaration(function)
              if function.name.name == "main" && function.parameters == []
            ->
              Ok(ast.FunctionDeclaration(
                ast.Function(
                  ..function,
                  documentation: [],
                  return_type: None,
                  body: ast.Block([], function.body.span),
                ),
              ))
            ast.ExternalDeclaration(external) ->
              Ok(ast.ExternalDeclaration(
                ast.External(..external, documentation: [], functions: []),
              ))
            _ -> Error(Nil)
          }
        })
      let uses =
        list.filter(file.uses, fn(value) {
          case value.reference {
            resolve.BuiltinReference("echo", _) -> True
            _ -> False
          }
        })
      compiler.Checked(
        ..file,
        lexed: lexer.Lexed([], []),
        parsed: parser.Output(
          ast.Module([], syntax.header, [], declarations),
          [],
        ),
        uses:,
      )
    })
  Report(..report, checked: check.Report(..report.checked, files:))
}

@external(erlang, "pooka_incremental_ffi", "read_report")
fn read_cached(
  path: String,
  key: BitArray,
  packages: List(String),
) -> Result(Report, Nil)

type OutputSnapshot

@external(erlang, "pooka_incremental_ffi", "snapshot_outputs")
fn snapshot_outputs(packages: List(String)) -> Result(OutputSnapshot, Nil)

@external(erlang, "pooka_incremental_ffi", "write_report")
fn write_cached(
  path: String,
  key: BitArray,
  outputs: OutputSnapshot,
  report: Report,
) -> Result(Nil, Nil)

fn compile_project(
  graph: package.Graph,
  mode: layout.Mode,
  snapshot: Result(stamp.Snapshot, Nil),
  source_bytes: Dict(String, BitArray),
  include_root: Bool,
) -> Result(Report, Failure) {
  let include_tests = mode == layout.Development
  use checked <- result.try(
    check.check_graph_from_snapshot(graph, include_tests, source_bytes)
    |> result.map_error(fn(error) {
      Failure(Error(Nil), [project_error.to_diagnostic(error)])
    }),
  )
  let paths = layout.erlang(checked.project.root, checked.project.name, mode)
  let fingerprint = beam.build_fingerprint()
  let reuse = simplifile.read_bits(paths.fingerprint) == Ok(fingerprint)
  // A build for a dependency's entry point leaves the root's own output, its
  // modules, application file and pruning, exactly as it was.
  let owners = case include_root {
    True -> list.append(checked.packages, [checked.project])
    False -> checked.packages
  }
  let runtime_owners =
    list.filter(owners, fn(owner) { owner.kind == dependency.Pooka })
  // Runtime modules have no source dependencies. Cold builds can prepare
  // them while type checking proceeds, with source errors reported first.
  let build_root = checked.project.root
  let start_runtime_early =
    !reuse && runtime_owners != [] && !check.has_errors(checked)
  use runtime_binaries <- beam.with_background(start_runtime_early, fn() {
    list.map(runtime_owners, fn(owner) {
      let owner_paths = layout.erlang(build_root, owner.name, mode)
      let name = runtime.name(owner.name)
      let cached = case reuse {
        True -> read_cached_beam(owner_paths, name)
        False -> Error(Nil)
      }
      let binary = case cached {
        Ok(binary) -> Ok(binary)
        Error(Nil) -> beam.runtime_binary_for(owner.name)
      }
      #(owner.name, binary)
    })
    |> dict.from_list
  })
  use inferred <- result.try(case infer.preview_build(checked) {
    Ok(inferred) -> {
      case diagnostic.has_errors(inferred.diagnostics) {
        True ->
          Error(recover_failure(graph, mode, checked, inferred.diagnostics))
        False -> Ok(inferred)
      }
    }
    Error(error) ->
      recover_failure(
        graph,
        mode,
        checked,
        check.display_diagnostics(checked, preview_failure(error).diagnostics),
      )
      |> Error
  })
  use Nil <- result.try(
    lockfile.validate(checked.project)
    |> result.map_error(fn(error) {
      Failure(Ok(checked), [project_error.to_diagnostic(error)])
    }),
  )
  let available =
    inferred.modules
    |> list.map(fn(value) { #(value.identity, value.inferred) })
    |> dict.from_list
  let production =
    list.filter(inferred.modules, fn(value) {
      string.starts_with(value.path, "src/")
    })
  let targets = case include_tests {
    True -> inferred.modules
    False -> production
  }
  let sources =
    checked.files
    |> list.map(fn(file) { #(file.path, file) })
    |> dict.from_list
  use work <- result.try(
    list.try_map(targets, fn(module) {
      use file <- result.try(
        dict.get(sources, module.path)
        |> result.map_error(fn(_) {
          failure(checked, module.path, "missing checked source")
        }),
      )
      let identity = case string.starts_with(module.path, "src/") {
        True -> module.identity
        False -> "$test/" <> module.identity
      }
      let namespace = checked.project.name
      let owner = package.module_owner(module.identity, namespace).0
      let target = layout.erlang(checked.project.root, owner, mode)
      let name = erlang.module_name(namespace, identity)
      let imports = erlang.import_codegen_inputs(file.parsed.module, available)
      let syntax = file.parsed.module
      let key = case module.expression_key {
        Error(Nil) -> None
        Ok(expressions) ->
          Some(
            codegen_key(#(
              fingerprint,
              namespace,
              identity,
              module.path,
              include_tests,
              file.source,
              module.inferred.functions,
              module.inferred.externals,
              expressions,
              imports,
            )),
          )
      }
      let cached = case reuse, key {
        True, Some(key) -> cached_artifact(target, name, key)
        _, _ -> Error(Nil)
      }
      Ok(case cached {
        Ok(artifact) -> ReusedArtifact(artifact)
        Error(Nil) ->
          CompileArtifact(fn() {
            Ok(compile_artifact(
              namespace,
              syntax,
              module,
              imports,
              identity,
              target,
              key,
              include_tests,
              reuse,
            ))
          })
      })
    }),
  )
  let jobs =
    list.filter_map(work, fn(value) {
      case value {
        ReusedArtifact(_) -> Error(Nil)
        CompileArtifact(run) -> Ok(run)
      }
    })
  // Lowering and BEAM compilation are CPU work. File writers retain the
  // smaller default window.
  let assert Ok(built) = beam.compile_jobs_bounded(jobs, 8)
  let #(_, outcomes) =
    list.map_fold(work, built, fn(built, value) {
      case value {
        ReusedArtifact(artifact) -> #(built, CompiledArtifact(artifact))
        CompileArtifact(_) -> {
          let assert [artifact, ..rest] = built
          #(rest, artifact)
        }
      }
    })
  // Preserve lowering-error precedence and module order from the serial path.
  use Nil <- result.try(
    case
      list.find_map(outcomes, fn(outcome) {
        case outcome {
          LoweringFailure(diagnostics) -> Ok(diagnostics)
          _ -> Error(Nil)
        }
      })
    {
      Ok(diagnostics) -> Error(Failure(Ok(checked), diagnostics))
      Error(Nil) -> Ok(Nil)
    },
  )
  use artifacts <- result.try(
    list.try_map(outcomes, fn(outcome) {
      case outcome {
        CompiledArtifact(artifact) -> Ok(artifact)
        BeamFailure(path, detail) -> Error(failure(checked, path, detail))
        LoweringFailure(diagnostics) -> Error(Failure(Ok(checked), diagnostics))
      }
    }),
  )
  let needs_native_library =
    list.any(owners, fn(owner) { owner.kind != dependency.Pooka })
  use native_library <- with_native_library(
    needs_native_library,
    paths.target,
    checked,
  )

  let prepared_runtimes = runtime_binaries()
  use runtimes <- result.try(
    list.try_map(runtime_owners, fn(owner) {
      let name = runtime.name(owner.name)
      let assert Ok(binary) = dict.get(prepared_runtimes, owner.name)
      use binary <- result.try(
        binary |> result.map_error(failure(checked, owner.root, _)),
      )
      use Nil <- result.try(case native_library {
        "" -> Ok(Nil)
        _ -> {
          let selected =
            list.filter(artifacts, fn(a) {
              string.starts_with(a.name, "pooka@" <> owner.name <> "@")
            })
          let resource =
            application.render_with_metadata(
              owner.name,
              owner.version,
              [name, ..list.map(selected, fn(a) { a.name })],
              [],
              owner.config,
            )
          native.stage_pooka(
            owner,
            native_library,
            [
              #(name, binary),
              ..list.map(selected, fn(a) { #(a.name, a.binary) })
            ],
            resource,
          )
          |> result.map_error(failure(checked, owner.root, _))
        }
      })
      Ok(#(owner.name, binary))
    }),
  )
  let runtimes = dict.from_list(runtimes)
  use packages <- result.try(
    list.try_map(owners, fn(owner) {
      let paths =
        layout.erlang(checked.project.root, native.application(owner), mode)
      let local =
        check.Report(
          ..checked,
          project: owner,
          files: list.filter(checked.files, fn(file) {
            package.owner(file.path, checked.project.name) == owner.name
          }),
        )
      let key = stamp.package_key(snapshot, owner.name)
      use #(foreign, resource, rebuilt) <- result.try(case owner.kind {
        dependency.Pooka ->
          cached_foreign(
            filepath.join(paths.artifacts, "foreign.cache"),
            stamp.foreign_key(snapshot, owner.name),
            fn() {
              foreign_modules(
                local,
                paths,
                include_tests && owner.name == checked.project.name,
              )
            },
          )
          |> result.map(fn(value) { #(value.0, None, value.1) })
        dependency.Beam(_, _) ->
          native.compile_cached(
            owner,
            native_library,
            filepath.join(paths.artifacts, "native.cache"),
            key,
            owners,
          )
          |> result.map(fn(value) { #(value.0.0, Some(value.0.1), value.1) })
          |> result.map_error(failure(checked, owner.root, _))
      })

      use natives <- result.try(case owner.kind {
        dependency.Pooka ->
          nif.prepare(
            owner,
            local.files,
            paths.package,
            paths.artifacts,
            native.application(owner),
            layout.mode_name(mode),
          )
          |> result.map_error(fn(error) { Failure(Ok(checked), [error]) })
        dependency.Beam(_, _) -> Ok(nif.Prepared([], []))
      })
      Ok(#(
        local,
        paths,
        list.append(foreign, natives.loaders),
        resource,
        rebuilt || natives.rebuilt != [],
      ))
    }),
  )
  let names = list.map(artifacts, fn(value) { value.name })
  let foreign_names =
    list.flat_map(packages, fn(p) { list.map(p.2, fn(value) { value.0 }) })
  let runtime_names =
    owners
    |> list.filter(fn(owner) { owner.kind == dependency.Pooka })
    |> list.map(fn(owner) { runtime.name(owner.name) })
  use Nil <- result.try(validate_foreign_names(
    checked,
    list.append(names, runtime_names),
    foreign_names,
  ))

  use Nil <- result.try(
    list.try_each(packages, fn(prepared) {
      let #(local, paths, foreign, native_resource, _) = prepared
      let selected =
        list.filter(artifacts, fn(a) {
          string.starts_with(a.name, "pooka@" <> local.project.name <> "@")
        })
      let fresh_beams = simplifile.is_directory(paths.ebin) == Ok(False)
      let fresh_artifacts =
        simplifile.is_directory(paths.artifacts) == Ok(False)
      let own_names = list.map(selected, fn(a) { a.name })
      let foreign_names = list.map(foreign, fn(value) { value.0 })
      use Nil <- result.try(
        list.try_each(
          [paths.ebin, paths.artifacts, paths.include],
          fn(directory) {
            simplifile.create_directory_all(directory)
            |> result.map_error(fn(error) {
              failure(local, directory, simplifile.describe_error(error))
            })
          },
        ),
      )
      use Nil <- result.try(case local.project.kind {
        dependency.Pooka ->
          case mode {
            layout.Development -> stage_priv(local, paths.package)
            layout.Production -> Ok(Nil)
          }
        dependency.Beam(_, _) ->
          native.stage_assets(
            native_library,
            native.application(local.project),
            paths.package,
          )
          |> result.map_error(failure(local, local.project.root, _))
      })
      let stage = fn(artifact: Artifact) {
        case artifact.generated {
          False -> Ok(Nil)
          True -> {
            use Nil <- result.try(write_artifact_bits(
              layout.beam(paths, artifact.name),
              artifact.binary,
              !fresh_beams,
            ))
            use Nil <- result.try(write_artifact_bits(
              layout.abstract_forms(paths, artifact.name),
              artifact.abstract,
              !fresh_artifacts,
            ))
            use Nil <- result.try(write_artifact_bits(
              beam_hash_path(paths, artifact.name),
              stamp.digest(artifact.binary),
              !fresh_artifacts,
            ))
            case artifact.codegen_key {
              Some(key) ->
                save_codegen(codegen_path(paths, artifact.name), key, #(
                  stamp.digest(artifact.abstract),
                  artifact.tests,
                ))
              None -> Nil
            }
            Ok(Nil)
          }
        }
      }
      use Nil <- result.try(
        case reuse {
          True -> list.try_each(selected, stage)
          False ->
            selected
            |> list.map(fn(artifact) { fn() { stage(artifact) } })
            |> beam.compile_jobs
            |> result.map(fn(_) { Nil })
        }
        |> result.map_error(fn(error) {
          failure(local, error.0, simplifile.describe_error(error.1))
        }),
      )
      use Nil <- result.try(case dict.get(runtimes, local.project.name) {
        Ok(binary) -> {
          let name = runtime.name(local.project.name)
          use Nil <- result.try(write_bits(
            local,
            layout.beam(paths, name),
            binary,
          ))
          write_bits(local, beam_hash_path(paths, name), stamp.digest(binary))
        }
        Error(Nil) -> Ok(Nil)
      })
      let root = local.project.name == checked.project.name
      // Remove the obsolete unqualified helper from earlier compiler output.
      // The package-qualified module is the only runtime this app owns.
      use Nil <- result.try(
        case simplifile.delete_file(layout.beam(paths, "pooka_runtime_ffi")) {
          Ok(Nil) | Error(simplifile.Enoent) -> Ok(Nil)
          Error(error) ->
            Error(failure(local, paths.ebin, simplifile.describe_error(error)))
        },
      )
      use Nil <- result.try(
        write_foreign(local, paths, foreign, [
          runtime.name(local.project.name),
          "pooka_runtime_ffi",
          ..names
        ]),
      )
      let requirements = case root && include_tests {
        True ->
          list.append(
            local.project.dependencies,
            local.project.dev_dependencies,
          )
        False -> local.project.dependencies
      }
      let resource = case native_resource {
        Some(resource) -> resource
        None ->
          application.render_with_metadata(
            local.project.name,
            local.project.version,
            list.flatten([
              [runtime.name(local.project.name), ..own_names],
              foreign_names,
            ]),
            native.applications(requirements, owners),
            local.project.config,
          )
      }
      use Nil <- result.try(write_text(
        local,
        filepath.join(paths.ebin, native.application(local.project) <> ".app"),
        resource,
      ))
      use Nil <- result.try(
        prune(local, paths.ebin, [".beam"], [
          runtime.name(local.project.name),
          ..list.append(own_names, foreign_names)
        ]),
      )
      use Nil <- result.try(
        prune(local, paths.artifacts, [".abstr", ".beam.hash", ".codegen"], [
          runtime.name(local.project.name),
          ..own_names
        ]),
      )
      write_text(
        local,
        paths.module_manifest,
        string.join(own_names, "\n") <> "\n",
      )
    }),
  )
  use Nil <- result.try(migrate_legacy(checked))
  use Nil <- result.try(write_bits(checked, paths.fingerprint, fingerprint))
  // A build for a dependency's entry point writes nothing else for the root,
  // so its artefact folder may not exist yet.
  use Nil <- result.try(
    simplifile.create_directory_all(paths.artifacts)
    |> result.map_error(fn(error) {
      failure(checked, paths.artifacts, simplifile.describe_error(error))
    }),
  )
  let managed = filepath.join(paths.artifacts, "dependencies")
  let dependency_names =
    list.map(checked.packages, fn(p) { native.application(p) })
  let previous = case simplifile.read(managed) {
    Ok(text) -> string.split(text, "\n")
    Error(_) -> []
  }
  use Nil <- result.try(
    list.try_each(previous, fn(name) {
      case
        project_name.validate(name),
        list.contains(dependency_names, name),
        name == checked.project.name
      {
        Ok(Nil), False, False ->
          simplifile.delete(
            layout.erlang(checked.project.root, name, mode).package,
          )
          |> result.map_error(fn(error) {
            failure(checked, name, simplifile.describe_error(error))
          })
        _, _, _ -> Ok(Nil)
      }
    }),
  )
  use Nil <- result.try(write_text(
    checked,
    managed,
    string.join(dependency_names, "\n"),
  ))
  use Nil <- result.try(
    lockfile.write(checked.project, checked.packages)
    |> result.map_error(fn(error) {
      Failure(Ok(checked), [project_error.to_diagnostic(error)])
    }),
  )
  let entry = case
    list.find(production, fn(module) { module.identity == "main" })
  {
    Error(Nil) -> Error(Nil)
    Ok(module) ->
      case
        list.find(module.inferred.functions, fn(value) {
          value.name.name == "main"
        })
      {
        Error(Nil) -> Error(Nil)
        Ok(function) ->
          case function.type_ {
            monotype.FunctionType([], _) ->
              Ok(erlang.module_name(checked.project.name, "main"))
            _ -> Error(Nil)
          }
      }
  }
  Ok(Report(
    checked,
    inferred.diagnostics,
    paths.ebin,
    names,
    entry,
    list.flat_map(artifacts, fn(value) { value.tests }),
    paths,
    artifacts
      |> list.filter(fn(value) { value.compiled })
      |> list.map(fn(value) { value.name }),
    False,
    list.flat_map(packages, fn(prepared) {
      case prepared.4 {
        True -> list.map(prepared.2, fn(value) { value.0 })
        False -> []
      }
    }),
    list.filter_map(packages, fn(prepared) {
      let name = prepared.0.project.name
      case
        { prepared.4 && prepared.2 != [] }
        || list.any(artifacts, fn(a) {
          a.compiled && string.starts_with(a.name, "pooka@" <> name <> "@")
        })
      {
        True -> Ok(name)
        False -> Error(Nil)
      }
    }),
  ))
}

/// Only native package builders need a temporary BEAM library tree.
fn with_native_library(
  enabled: Bool,
  target: String,
  checked: check.Report,
  run: fn(String) -> Result(a, Failure),
) -> Result(a, Failure) {
  case enabled {
    False -> run("")
    True -> {
      use directory <- result.try(
        native.directory(target)
        |> result.map_error(failure(checked, target, _)),
      )
      native.using_directory(directory, fn() { run(directory) })
    }
  }
}

/// Keep the forms local to a single worker from lowering through emission.
fn compile_artifact(
  namespace: String,
  syntax: ast.Module,
  module: infer.TypedModule,
  imports: Dict(String, erlang.ImportedCodegen),
  identity: String,
  target: layout.Layout,
  key: Option(BitArray),
  include_tests: Bool,
  reuse: Bool,
) -> ArtifactOutcome {
  case
    generate_artifact(
      namespace,
      syntax,
      module,
      imports,
      identity,
      include_tests,
    )
  {
    Error(errors) -> LoweringFailure(errors)
    Ok(generated) -> {
      let #(prepared, abstract) = beam.prepare_forms(generated.forms)
      case compile_module(target, generated.name, prepared, abstract, reuse) {
        Error(detail) -> BeamFailure(module.path, detail)
        Ok(#(binary, compiled)) ->
          CompiledArtifact(Artifact(
            generated.name,
            abstract,
            binary,
            compiled,
            list.map(generated.tests, fn(test_case) {
              Test(
                generated.name,
                test_case.name,
                test_case.description,
                module.path,
                test_case.span,
                test_case.skipped,
              )
            }),
            key,
            True,
          ))
      }
    }
  }
}

fn generate_artifact(
  namespace: String,
  syntax: ast.Module,
  module: infer.TypedModule,
  imports: Dict(String, erlang.ImportedCodegen),
  identity: String,
  include_tests: Bool,
) -> Result(erlang.Output, List(Diagnostic)) {
  use full <- result.try(
    module.materialize()
    |> result.map_error(fn(feature) {
      [infer.unsupported_diagnostic(module.path, feature)]
    }),
  )
  use typed <- result.try(typed_ast.checked(syntax, full, module.path))
  use generated <- result.try(
    erlang.generate_with_imports(
      typed,
      namespace,
      identity,
      imports,
      include_tests,
    )
    |> result.map_error(fn(error) {
      [
        diagnostic.error("codegen.unsupported", "unsupported code generation")
        |> diagnostic.primary(
          location.new(module.path, error.span),
          error.feature,
        )
        |> diagnostic.conclusion(
          "This construct is not supported by the executable core yet.",
        ),
      ]
    }),
  )
  Ok(
    erlang.Output(
      ..generated,
      forms: runtime.scope(
        generated.forms,
        package.module_owner(module.identity, namespace).0,
      ),
    ),
  )
}

@external(erlang, "pooka_incremental_ffi", "digest")
fn codegen_key(inputs: a) -> BitArray

@external(erlang, "pooka_incremental_ffi", "load_codegen")
fn load_codegen(
  path: String,
  key: BitArray,
) -> Result(#(BitArray, List(Test)), Nil)

@external(erlang, "pooka_incremental_ffi", "save_codegen")
fn save_codegen(
  path: String,
  key: BitArray,
  data: #(BitArray, List(Test)),
) -> Nil

fn codegen_path(paths: layout.Layout, name: String) -> String {
  filepath.join(paths.artifacts, name <> ".codegen")
}

fn cached_artifact(
  paths: layout.Layout,
  name: String,
  key: BitArray,
) -> Result(Artifact, Nil) {
  use metadata <- result.try(load_codegen(codegen_path(paths, name), key))
  use abstract <- result.try(
    simplifile.read_bits(layout.abstract_forms(paths, name))
    |> result.map_error(fn(_) { Nil }),
  )
  case stamp.digest(abstract) == metadata.0 {
    False -> Error(Nil)
    True -> {
      use binary <- result.try(read_cached_beam(paths, name))
      Ok(Artifact(name, abstract, binary, False, metadata.1, None, False))
    }
  }
}

@external(erlang, "pooka_incremental_ffi", "foreign")
fn cached_foreign(
  path: String,
  key: BitArray,
  run: fn() -> Result(List(#(String, BitArray)), Failure),
) -> Result(#(List(#(String, BitArray)), Bool), Failure)

// Keep the package's resource directory beside ebin, where code:priv_dir/1
// looks for it. Replace the previous copy so deleted resources stay deleted.
fn stage_priv(local: check.Report, package: String) -> Result(Nil, Failure) {
  let source = filepath.join(local.project.root, "priv")
  let destination = filepath.join(package, "priv")
  use Nil <- result.try(case simplifile.delete(destination) {
    Ok(Nil) | Error(simplifile.Enoent) -> Ok(Nil)
    Error(error) ->
      Error(failure(local, destination, simplifile.describe_error(error)))
  })
  case simplifile.exists(source, False) {
    Ok(False) -> Ok(Nil)
    Ok(True) -> {
      case simplifile.is_directory(source) {
        Ok(True) -> copy_priv(local, source, destination)
        Ok(False) -> Error(failure(local, source, "priv must be a directory"))
        Error(error) ->
          Error(failure(local, source, simplifile.describe_error(error)))
      }
    }
    Error(error) ->
      Error(failure(local, source, simplifile.describe_error(error)))
  }
}

fn copy_priv(
  local: check.Report,
  source: String,
  destination: String,
) -> Result(Nil, Failure) {
  // Shipment resources also reject symlinks. Avoid following links out of
  // the package or back into an ancestor of the directory being copied.
  use symlink <- result.try(
    simplifile.is_symlink(source)
    |> result.map_error(fn(error) {
      failure(local, source, simplifile.describe_error(error))
    }),
  )
  case symlink {
    True ->
      Error(failure(local, source, "priv resources cannot be symbolic links"))
    False -> {
      use info <- result.try(
        simplifile.file_info(source)
        |> result.map_error(fn(error) {
          failure(local, source, simplifile.describe_error(error))
        }),
      )
      case simplifile.file_info_type(info) {
        simplifile.Directory -> {
          use Nil <- result.try(
            simplifile.create_directory_all(destination)
            |> result.map_error(fn(error) {
              failure(local, destination, simplifile.describe_error(error))
            }),
          )
          use entries <- result.try(
            simplifile.read_directory(source)
            |> result.map_error(fn(error) {
              failure(local, source, simplifile.describe_error(error))
            }),
          )
          list.try_each(entries, fn(name) {
            copy_priv(
              local,
              filepath.join(source, name),
              filepath.join(destination, name),
            )
          })
        }
        simplifile.File ->
          simplifile.copy_file(source, destination)
          |> result.map_error(fn(error) {
            failure(local, destination, simplifile.describe_error(error))
          })
        _ -> Error(failure(local, source, "expected a regular priv resource"))
      }
    }
  }
}

fn failure(checked: check.Report, path: String, detail: String) -> Failure {
  Failure(Ok(checked), [
    diagnostic.error("build.failed", "build failed")
    |> diagnostic.conclusion(path <> ": " <> detail),
  ])
}

/// Reuse the editor's recovery pass for failed development compilation.
/// The ordinary build remains authoritative and successful builds do not recheck.
fn recover_failure(
  graph: package.Graph,
  mode: layout.Mode,
  checked: check.Report,
  original: List(Diagnostic),
) -> Failure {
  case mode {
    layout.Production -> Failure(Ok(checked), original)
    layout.Development ->
      case check.check_graph_with_overlays(graph, True, dict.new(), True) {
        Error(_) -> Failure(Ok(checked), original)
        Ok(recovered) -> {
          let extra = case infer.preview_in_memory(recovered) {
            Ok(report) -> report.diagnostics
            Error(infer.InvalidProgram(report)) -> check.diagnostics(report)
            Error(_) -> check.diagnostics(recovered)
          }
          Failure(
            Ok(recovered),
            list.append(original, extra) |> list.unique |> diagnostic.sort,
          )
        }
      }
  }
}

fn preview_failure(error: infer.PreviewError) -> Failure {
  case error {
    infer.ProjectFailed(error) ->
      Failure(Error(Nil), [project_error.to_diagnostic(error)])
    infer.InvalidProgram(checked) ->
      Failure(Ok(checked), check.diagnostics(checked))
    infer.UnsupportedSource(path, feature) ->
      Failure(Error(Nil), [infer.unsupported_diagnostic(path, feature)])
  }
}

fn compile_module(
  paths: layout.Layout,
  name: String,
  forms: beam.PreparedForms,
  abstract: BitArray,
  reuse: Bool,
) -> Result(#(BitArray, Bool), String) {
  let cached = case
    reuse
    && simplifile.read_bits(layout.abstract_forms(paths, name)) == Ok(abstract)
  {
    True -> read_cached_beam(paths, name)
    False -> Error(Nil)
  }
  case cached {
    Ok(binary) -> Ok(#(binary, False))
    Error(Nil) ->
      beam.compile_prepared(forms) |> result.map(fn(binary) { #(binary, True) })
  }
}

/// A reusable BEAM must have the expected module name and recorded checksum.
/// Callers first check the compiler fingerprint to invalidate old toolchains.
fn read_cached_beam(
  paths: layout.Layout,
  name: String,
) -> Result(BitArray, Nil) {
  use binary <- result.try(
    simplifile.read_bits(layout.beam(paths, name))
    |> result.map_error(fn(_) { Nil }),
  )
  case
    beam.valid_module(binary, name)
    && simplifile.read_bits(beam_hash_path(paths, name))
    == Ok(stamp.digest(binary))
  {
    True -> Ok(binary)
    False -> Error(Nil)
  }
}

fn beam_hash_path(paths: layout.Layout, name: String) -> String {
  filepath.join(paths.artifacts, name <> ".beam.hash")
}

fn write_bits(
  checked: check.Report,
  path: String,
  contents: BitArray,
) -> Result(Nil, Failure) {
  write_artifact_bits(path, contents, True)
  |> result.map_error(fn(error) {
    failure(checked, error.0, simplifile.describe_error(error.1))
  })
}

fn write_artifact_bits(
  path: String,
  contents: BitArray,
  compare_existing: Bool,
) -> Result(Nil, #(String, simplifile.FileError)) {
  case compare_existing && simplifile.read_bits(path) == Ok(contents) {
    True -> Ok(Nil)
    False ->
      simplifile.write_bits(path, contents)
      |> result.map_error(fn(error) { #(path, error) })
  }
}

fn write_text(
  checked: check.Report,
  path: String,
  contents: String,
) -> Result(Nil, Failure) {
  case simplifile.read(path) == Ok(contents) {
    True -> Ok(Nil)
    False ->
      simplifile.write(path, contents)
      |> result.map_error(fn(error) {
        failure(checked, path, simplifile.describe_error(error))
      })
  }
}

fn prune(
  checked: check.Report,
  directory: String,
  extensions: List(String),
  current: List(String),
) -> Result(Nil, Failure) {
  let prefix = "pooka@" <> checked.project.name <> "@"
  let retained =
    list.flat_map(current, fn(name) {
      list.map(extensions, fn(extension) { name <> extension })
    })
    |> set.from_list
  use entries <- result.try(case simplifile.read_directory(directory) {
    Ok(entries) -> Ok(entries)
    Error(simplifile.Enoent) -> Ok([])
    Error(error) ->
      Error(failure(checked, directory, simplifile.describe_error(error)))
  })
  list.try_each(entries, fn(entry) {
    let obsolete =
      string.starts_with(entry, prefix)
      && {
        // Generated Erlang source is obsolete in every output directory.
        string.ends_with(entry, ".erl")
        || {
          !set.contains(retained, entry)
          && list.any(extensions, fn(extension) {
            string.ends_with(entry, extension)
          })
        }
      }
    case obsolete {
      False -> Ok(Nil)
      True ->
        simplifile.delete_file(filepath.join(directory, entry))
        |> result.map_error(fn(error) {
          failure(checked, directory, simplifile.describe_error(error))
        })
    }
  })
}

fn migrate_legacy(checked: check.Report) -> Result(Nil, Failure) {
  let legacy = filepath.join(checked.project.root, "build/erlang")
  case simplifile.is_symlink(legacy) {
    Ok(True) -> Ok(Nil)
    Error(simplifile.Enoent) -> Ok(Nil)
    Error(error) ->
      Error(failure(checked, legacy, simplifile.describe_error(error)))
    Ok(False) -> {
      use Nil <- result.try(prune(checked, legacy, [".beam"], []))
      use Nil <- result.try(
        case
          simplifile.delete_file(filepath.join(legacy, "pooka_runtime_ffi.beam"))
        {
          Ok(Nil) | Error(simplifile.Enoent) -> Ok(Nil)
          Error(error) ->
            Error(failure(checked, legacy, simplifile.describe_error(error)))
        },
      )
      case simplifile.read_directory(legacy) {
        Ok([]) ->
          simplifile.delete(legacy)
          |> result.map_error(fn(error) {
            failure(checked, legacy, simplifile.describe_error(error))
          })
        _ -> Ok(Nil)
      }
    }
  }
}

fn foreign_modules(
  checked: check.Report,
  paths: layout.Layout,
  include_tests: Bool,
) -> Result(List(#(String, BitArray)), Failure) {
  let compile = case include_tests {
    True -> foreign.compile_tests
    False -> foreign.compile
  }
  compile(checked.project.root, filepath.join(paths.artifacts, "foreign"))
  |> result.map_error(fn(error) {
    Failure(Ok(checked), [foreign.to_diagnostic(error, checked.project.root)])
  })
}

fn foreign_manifest(paths: layout.Layout) -> String {
  filepath.join(paths.artifacts, "foreign_modules")
}

fn write_foreign(
  checked: check.Report,
  paths: layout.Layout,
  modules: List(#(String, BitArray)),
  protected: List(String),
) -> Result(Nil, Failure) {
  let names = list.map(modules, fn(module) { module.0 })
  let previous = case simplifile.read(foreign_manifest(paths)) {
    Ok(text) -> string.split(text, "\n") |> list.filter(fn(name) { name != "" })
    Error(_) -> []
  }
  use Nil <- result.try(
    previous
    |> list.filter(fn(name) {
      !list.contains(names, name) && !list.contains(protected, name)
    })
    |> list.try_each(fn(name) {
      case simplifile.delete_file(layout.beam(paths, name)) {
        Ok(Nil) | Error(simplifile.Enoent) -> Ok(Nil)
        Error(error) ->
          Error(failure(
            checked,
            layout.beam(paths, name),
            simplifile.describe_error(error),
          ))
      }
    }),
  )
  use Nil <- result.try(
    list.try_each(modules, fn(module) {
      write_bits(checked, layout.beam(paths, module.0), module.1)
    }),
  )
  write_text(checked, foreign_manifest(paths), string.join(names, "\n") <> "\n")
}

fn validate_foreign_names(
  checked: check.Report,
  generated: List(String),
  foreign: List(String),
) -> Result(Nil, Failure) {
  let protected = ["pooka_runtime_ffi", ..generated]
  let collisions =
    foreign
    |> list.filter(fn(name) {
      list.contains(protected, name)
      || list.count(foreign, fn(other) { other == name }) > 1
    })
    |> list.unique
  case collisions {
    [] -> Ok(Nil)
    _ ->
      Error(
        Failure(Ok(checked), [
          diagnostic.error(
            "build.foreign_module_collision",
            "foreign module name collision",
          )
          |> diagnostic.conclusion(
            "These foreign module names have more than one owner: "
            <> string.join(collisions, ", ")
            <> ".",
          )
          |> diagnostic.help(
            "Rename the foreign module or its conflicting declaration before building.",
          ),
        ]),
      )
  }
}
