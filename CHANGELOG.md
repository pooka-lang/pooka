# Changelog

## Unreleased

- Describe `--check` in `pooka docs --help`.

## 0.7.0 - 2026-12-21

### Compiler and tooling

- Exit with status 1 when the compiler terminates unexpectedly (#221).
- Add `pooka docs --check`, which builds and runs the complete programs in the README, documentation pages and doc comments. `pooka ignore` skips a block and `pooka no_run` builds it without running it (#224).
- Show when a release Hex holds for approval expires, and explain why it was held. `pooka publish --wait` waits until an owner approves, rejects or lets it expire (#225).
- Offer to save a Hex API key typed at the `pooka publish` prompt, encrypted with a local password, so later publishes ask only for that password. `pooka publish --forget-key` removes it (#229).

### Performance

- Reuse each module's inferred types between language server checks when its source and imported interfaces are unchanged, so an edit infers only the modules it can affect. A body edit in Jinks now rechecks in about 360 ms instead of about 2.9 s (#226).

## 0.6.0 - 2026-12-13

### Compiler and tooling

- Recover independent diagnostics in `pooka check` after a source parse error (#205).
- Report Hex registry request failures without trying older releases (#208).
- Smoke-test packaged compilers with a published Hex dependency and a standalone escript export (#136).

### Performance

- Index exported declarations only for modules that are imported (#219).
- Reduce repeated inference, code generation, and cache work on clean builds (#217).
- Stage generated module artifacts in parallel on cold builds (#215).
- Reuse the source bytes read during the initial build snapshot (#213).
- Prepare saved type reports on the build cache writer (#167).
- Hash source text for ordinary module analysis cache keys during builds (#202).
- Collect free type variables in one set during type inference (#200).
- Scan each build artifact directory once and index the filenames to keep (#198).
- Build the polymorphic built-in schemes from their known quantifiers (#195).
- Index declarations for single-member inference groups (#194).
- Limit the import collision index to names introduced by imports (#192).
- Skip traversal for empty type substitutions and imported bindings (#190).
- Compile package runtimes alongside type inference on clean builds (#188).
- Reduce filesystem work when writing build caches atomically (#186).
- Reuse the lexer token list when parser setup has nothing to discard (#184).
- Check numeric separators by inspecting each underscore's neighbours (#181).
- Scan comment and string text in runs between delimiters (#179).
- Skip escape validation for plain string literals (#177).
- Scan ASCII identifiers without Unicode case conversion (#176).
- Skip disk-cache preparation when checking unsaved editor buffers (#174).
- Reuse type-checking metadata when multiple modules import the same dependency (#172).
- Skip the dependency graph traversal for independent functions (#168).
- Skip unused-declaration reachability checks in public-only modules (#170).
- Overlap writing reusable type reports with build inference (#165).
- Skip the temporary native library tree when the build uses no native package compiler (#163).
- Limit BEAM external-input discovery to foreign artifacts during build validation (#161).
- Index module names and package entry modules once during project checks (#159).
- Avoid scanning the active import path at every step of cycle detection (#157).
- Defer loading cached expression state until a module needs new BEAM output (#155).
- Skip unnecessary type-environment scans when checking call arguments (#153).
- Reuse the parsed syntax and structural checks of unchanged sources during incremental builds (#149).
- Skip rigid-variable escape scans for callables that introduce no universal variables (#150).
- Carry only reachable type substitutions across imports without nominal metadata (#147).
- Lower modules and compile their BEAM files within the same worker, leaving reused artifacts out of the pool (#145).
- Resolve names and run unused-declaration checks once after collecting package exports (#143).
- Skip type-environment scans when inferred function types contain no free variables (#141).
- Store a smaller build report after compiling, keeping diagnostics and command metadata (#139).
- Reuse generated forms for unchanged modules during incremental builds (#137).

### LSP

- Suppress unused-import warnings on unresolved imports (#206).
- Compare saved-file diagnostics with `pooka check --json` in CI (#135).
- Check new project files before dependency downloads and refresh open buffers when dependencies become available.
- Suggest the module that exports the member used in a qualified call such as `string.split`, including modules from direct dependencies.
- Offer a plain module import when a selective import already binds its name, preserving other uses of the selective import.
- Show public module paths in hover types.

## 0.5.0 - 2026-12-01

### LSP

- Suggest imports for unresolved names exported by visible modules.
- Remove unused imports and selective import members in a single active-file edit.
- Organize imports in the active file, sorting modules and removing identical imports.
- Generate an explicit constructor from the uninitialized fields of a class in the active file.

- Show incoming and outgoing calls for resolved functions and methods (#110).
- Cancel queued editor navigation and completion requests when the client no longer needs them (#109).
- Go to the declaration of a value’s inferred nominal type (#108).
- Refresh workspace symbol search when editor folders are added or removed (#107).
- Highlight resolved references in the current editor buffer (#106).
- Run an individual saved test from an editor code lens (#89).
- Highlight declarations and resolved lexical names with semantic tokens, including in incomplete buffers (#88).
- Rename local bindings, module functions, and selective import aliases with versioned edits (#86).
- Find references across project files using resolved declaration identities (#85).
- Search project declarations by name from the editor, including unsaved declarations (#87).
- Show callable signatures and the active parameter while writing calls (#83).
- Offer versioned editor quick fixes for precise compiler suggestions (#84).
- Complete names in scope, module exports, and members of typed receivers in unsaved buffers (#81).
- Reuse checked and inferred project snapshots for repeated hover and definition requests within the same editor revision (#82).
- Show inferred types, callable signatures, and available declaration docs on hover (#80).

### Fixed

- Accept Rebar dependency overrides that only clear plugins, as used by PGO.
- Build parameter-only subclass fields in one tuple update (#124).
- Preserve tail calls when a binding contains nested Result propagation (#123).
- Generate fresh Result propagation variables across nested closures (#121).
- Emit UTF-8 string segments directly as Erlang binary segments (#118).
- Report the same unused local bindings in `pooka check` and the editor for saved, valid files.
- Show the callee's type when a value cannot be called (#90).
- Point to the receiver and show its type when it has no members (#91).
- Point to the original binding when an assignment targets an immutable local or parameter (#92).
- Keep tail calls in functions that propagate results through direct bindings (#117).

## 0.4.0 - 2026-11-23

### LSP

- Add `pooka lsp` with live offline diagnostics, formatting, document outlines, and go-to-definition for local names, imports, constructors, and typed members (#77).

### Fixed

- Report additional recoverable compiler errors and warnings together when a development build fails (#78).

- Stage each Pooka package’s `priv/` resources in the development build so `code:priv_dir/1` works in `pooka run` and `pooka test` (#66).

- Resolve Markdown links from the README and guides to their configured HTML pages, including heading fragments (#64).

- Keep the earlier argument constraint in generic call errors, so conflicting keys and factories point to both arguments (#61). Thanks [Ridderby](https://github.com/Ridderby) for catching this!

- Check immutable container literals against their expected interface types, allowing different implementing classes and actors in annotated lists, nested containers, arguments, and returns (#60).

### Performance

- Skip disk-cache preparation when checking unsaved editor buffers (#174).
- Restore compatible compiled Hex dependencies from the user cache after cleaning a workspace.

- Allow up to eight parallel Erlang source jobs in the isolated native compiler.

- Store only module-local type state in the analysis cache and reattach current imports on a cache hit.

- Reuse unchanged package runtime BEAMs across builds when their toolchain fingerprint, module name, and checksum match.

- Discover Erlang header inputs concurrently using a bounded worker queue.

- Reuse guarded Erlang header-discovery plans across builds and recheck candidate paths for changes.

## 0.3.3 - 2026-11-20

### Fixed

- Let root Git and local dependencies satisfy transitive Hex requirements for the same package, checking every version constraint and retaining the selected source in the lockfile (#58).

- Lower safe match guards as native Erlang clause guards while retaining ordered evaluation for calls, division, string concatenation, and floating-point arithmetic (#55).

- Emit direct calls for unshadowed local functions so Erlang can reuse binary match contexts in recursive scans (#54).

- Compile ordinary unguarded match arms as native Erlang case clauses, avoiding per-arm fallback closures while preserving ordered guarded and alternative matches (#52).

- Build only the dependencies when `pooka run -m` selects a dependency's entry point, by package name or as `package:module`. A development tool such as a code generator now runs while the project it serves does not compile, and no longer waits for that project to compile first. The root project's output is left untouched, and the partial build is never cached.

## 0.3.2

### Fixed

- Forward arguments after `pooka run -m <target>` without requiring `--`, including tool-owned help and option names. Preserve explicit separators and the default program's argument rules.
- Keep generated runtime metadata portable and remove private runtime frames from actor and supervisor crash reports while preserving foreign source frames (#49).
- Report dependency runtime locations using package-qualified source names instead of internal `$package` paths, including exported programs and structured failure terms (#48).

## 0.3.1

### Fixed

- Resolve `pooka run -m <package>` to the package entry point, ignoring modules without a zero-argument `main()` and preserving explicit module selectors.
- Compile Elixir Hex dependencies with Mix using Pooka's resolved dependency graph, and explain when Elixir is missing (#45).
- Preserve native private resources through cached builds and exports, including Elixir runtime applications declared in package metadata.
- Compile root-project foreign test helpers from `test/ffi` during development builds, keeping them out of dependency builds and production exports.
- Keep variables from evaluated bindings monomorphic so one allocated mailbox or storage capability cannot be used with incompatible types; retain polymorphism for syntactic values and fresh factories.

### Documentation

- Use pooka.run for documentation and installation links; remove the repository documentation directory and the README language example.

## 0.3.0

### Added

- Evaluate rebar configuration scripts in an isolated VM and ignore dependency development-only plugins and hooks, while rejecting unsupported compilation hooks and native build steps (#19).
- Allow package-private main modules in dependencies and select project or dependency entry points with `pooka run -m`, preserving forwarded arguments and diagnosing ambiguous or missing targets (#32).
- Warn when non-final expression statements discard a Result, while keeping explicit discards and returned values quiet (#15).
- Warn before publishing production code that uses the echo builtin, including cached builds and non-interactive publication, without rejecting intentional debug output (#21).
- Allow module functions named `new`, including local calls, imports and function references, while preserving class and actor constructors (#16).
- Guide interactive Hex publication with hidden, per-invocation API keys, bounded authentication retries and explicit verification prompts, preserving completed upload stages and non-interactive CI behaviour (#33).

### Performance

- Skip disk-cache preparation when checking unsaved editor buffers (#174).
- Ignore unrelated shell variables in ordinary build fingerprints while retaining compiler flags, executable resolution and conservative environment tracking for custom native commands and rebar scripts (#23).
- Compile independent generated BEAM modules and native Erlang sources with bounded workers, retaining source-ordered diagnostics and isolated native compiler state (#27).
- Batch native Erlang sources to avoid starting a compiler VM for every module, preserving first-file order, options and source diagnostics (#24).

### Bug fixes

- Infer shared generic call arguments from their nearest compatible base before checking callback bodies, preserving invariant class arguments, function inputs and captured variables (#12).
- Preserve panic and todo source locations through tail calls, expose them in crash and test reports, and hide compiler-private runtime frames (#29).
- Inspect class hierarchies using checked layouts, displaying the most-derived class and inherited fields without extension padding in echo and test failures (#14).
- Generate API documentation only for the current package, keeping dependency modules and internal `$package` paths out of its pages and navigation.
- Read published native application resources when no `.app.src` exists, preserving metadata and diagnosing invalid resources clearly (#17).
- Reject classes, actors, interfaces and enums that reuse built-in type names, pointing to the declaration before misleading type errors appear (#13).
- Align command activity labels with dependency downloads and format download durations using the same readable units as build times.
- Reuse unchanged native dependencies after application edits by validating staged headers through relocatable cache paths; keep external resource filenames intact (#22).
- Keep incremental snapshots usable when dependency headers are not yet available through compiled application paths, while tracking transitive includes and falling back safely for uncertain inputs (#18).

## 0.2.0

### Added

- Share match arms with pattern alternatives such as `[] | ["--help"] | ["-h"] -> help()`, including guards and compatible bindings (#6).

- Construct lists with spread tails such as `[first, second, ..rest]`, lowered directly to cons cells (#3).

- Read tuple elements with zero-based projections such as `pair.0`, including chained projections and compile-time bounds checks (#4).

### Bug fixes

- Respect explicit local binding annotations during generic inference, including nested containers and destructured patterns (#1).

- Fix misleading “unknown module” diagnostics when an imported module fails to parse (#5).
- Keep declared function signatures available after body errors, avoiding misleading follow-on diagnostics at correct call sites (#2).

## 0.1.0

- Initial release of the Pooka compiler and CLI.
- Licensed under the Apache License, Version 2.0.
