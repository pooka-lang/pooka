//// Walk the expression and let each small promise constrain the next.
////
//// Infer expressions under lexical and control-flow contexts, recording types by
//// source span. Expected callback parameters arrive before their bodies are
//// checked; rigid annotations prevent a universal promise from becoming one
//// convenient concrete type.
////
//// ```text
//// apply(User("Ada"), fn(user) { user.name }) gives user the User type
//// ```
////
//// There are four useful rooms to visit before changing an inference rule:
////
//// - expression_type records each expression result for later code generation.
//// - require checks directional compatibility and retains diagnostic evidence.
//// - callable_expected establishes parameters, universal promises and a return.
//// - binding_statement generalizes only variables that are not captured outside.
////
//// Environment is lexical scope. Context carries return, loop, generic and actor
//// constraints; neither should accidentally leak out of a nested callable.
//// State carries substitutions and nominal metadata shared by the inference work.
//// Diagnostics travel beside a recoverable result so one mistake can be reported
//// without making every subsequent name look unknown.
////
//// For example, a callback reading user.name needs User before its body is
//// checked. A generic identity annotation needs the opposite caution: its a must
//// stay rigid until the implementation has proved it did not secretly mean Int.

// SPDX-License-Identifier: Apache-2.0

import compiler/parser/ast
import compiler/typesystem/bit_array
import compiler/typesystem/bit_array_layout
import compiler/typesystem/call_constraints
import compiler/typesystem/exhaustiveness
import compiler/typesystem/monotype.{type Type}
import compiler/typesystem/nominal
import compiler/typesystem/scheme.{type Scheme}
import compiler/typesystem/unify
import diagnostics/diagnostic.{type Diagnostic}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import utilities/location.{type Span}
import utilities/text

pub type Binding {
  Binding(scheme: Scheme, span: Span)

  ModuleBinding(
    identity: String,
    declarations: Dict(String, Scheme),
    namespaces: Dict(String, Dict(String, Scheme)),
  )

  NamespaceBinding(name: String, functions: Dict(String, Scheme))
  ClassBinding(identity: nominal.Identity)
  InterfaceBinding(identity: nominal.Identity)

  EnumBinding(identity: nominal.Identity)
}

pub type Environment =
  Dict(String, Binding)

pub type Unsupported {
  Unsupported(span: Span, feature: String)
}

type Region {
  Ordinary
  Guard
}

type Context {
  Context(
    returns: Option(Type),
    loop: Option(Type),
    region: Region,
    generics: Dict(String, Type),
    constructing: Option(nominal.Identity),
    actor_writes: Bool,
  )
}

pub type Inferred {
  Inferred(type_: Type, state: unify.State, diagnostics: List(Diagnostic))
}

/// Infer one expression under the supplied bindings and settle its finalized
/// primitive constraints. Return diagnostics together with the inferred state.
///
/// ```text
/// fn(x) { x } -> fn(a) -> a; [1, "oak"] -> element mismatch
/// ```
pub fn infer(
  expression: ast.Expression,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  let context = Context(None, None, Ordinary, dict.new(), None, False)
  let #(core, state) = core_environment(state)
  expression_type(
    expression,
    dict.merge(core, environment),
    state,
    path,
    context,
  )
  |> result.map(fn(value) {
    let #(state, errors) =
      unify.settle_primitives(value.state, unify.pending_variables(value.state))
    let type_ = case diagnostic.has_errors(errors) {
      True -> monotype.ErrorType
      False -> unify.apply(value.type_, state)
    }
    Inferred(type_, state, list.append(value.diagnostics, errors))
  })
}

fn inferred(type_: Type, state: unify.State) -> Inferred {
  Inferred(type_, state, [])
}

/// Check a found value against an expected type through directional subsumption.
/// Failure preserves the original state and adds labelled evidence.
///
/// ```text
/// expected Ref, found Tmp -> accepted; expected Tmp, found Ref -> rejected
/// ```
fn require(
  value: Inferred,
  expected: Type,
  expected_span: Span,
  found_span: Span,
  path: String,
  reason: String,
) -> Inferred {
  let origin =
    unify.Origin(
      location.new(path, expected_span),
      location.new(path, found_span),
      reason,
    )

  case unify.subsume(expected, value.type_, origin, value.state) {
    Ok(state) -> Inferred(..value, state:)
    Error(error) ->
      Inferred(
        monotype.ErrorType,
        value.state,
        list.append(value.diagnostics, [unify.to_diagnostic(error)]),
      )
  }
}

/// Instantiate ordinary bound schemes at a name use, while preserving the special
/// identities of classes, modules and interfaces.
///
/// ```text
/// two uses of generalized identity receive fresh argument variables
/// ```
fn lookup(
  name: String,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Inferred {
  case dict.get(environment, name) {
    Ok(Binding(scheme, _)) -> {
      let #(type_, state) = scheme.instantiate(scheme, state)
      inferred(type_, state)
    }
    Ok(ClassBinding(identity)) -> class_constructor(identity, span, state, path)
    Ok(InterfaceBinding(_)) ->
      Inferred(monotype.ErrorType, state, [
        diagnostic.error("type.interface_as_value", "interface used as a value")
        |> diagnostic.primary(
          location.new(path, span),
          "An interface describes behavior and has no constructor.",
        ),
      ])
    Ok(NamespaceBinding(..)) ->
      Inferred(monotype.ErrorType, state, [namespace_as_value(name, span, path)])
    Ok(EnumBinding(identity)) ->
      Inferred(monotype.ErrorType, state, [
        enum_as_value(identity, span, state, path),
      ])
    Ok(ModuleBinding(identity, _, _)) ->
      Inferred(monotype.ErrorType, state, [
        diagnostic.error("type.module_as_value", "module used as a value")
        |> diagnostic.primary(
          location.new(path, span),
          "`" <> name <> "` names module `" <> identity <> "`",
        )
        |> diagnostic.conclusion(
          "Select a public declaration with module qualification.",
        ),
      ])
    Error(Nil) ->
      Inferred(monotype.ErrorType, state, [
        diagnostic.error("type.unknown_name", "unknown name")
        |> diagnostic.primary(
          location.new(path, span),
          "`" <> name <> "` is not in scope",
        )
        |> diagnostic.conclusion(
          "No lexical binding named `" <> name <> "` is available here.",
        ),
      ])
  }
}

/// Infer and remember an expression's type by source span. The remembered result
/// is the bridge from inference to typed lowering.
///
/// ```text
/// source span for 5 / 2 -> Int metadata
/// ```
fn expression_type(
  value: ast.Expression,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  expression_inner(value, environment, state, path, context)
  |> result.map(fn(report) {
    Inferred(
      ..report,
      state: unify.remember_expression(
        report.state,
        path,
        ast.expression_span(value),
        report.type_,
      ),
    )
  })
}

/// Let an explicit interface view reach literal children before they choose
/// their first concrete element type. Ordinary inference still owns expressions
/// with no such view; a shared interface is never guessed from matching methods.
///
/// ```pooka
/// let lights: List(Glowing) = [Firefly(), Moon("full")]
/// // Each element keeps its value and is checked against Glowing.
/// ```
fn expression_expected(
  value: ast.Expression,
  expected: Option(Type),
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  case expected {
    Some(expected) ->
      case has_interface_view(unify.apply(expected, state)) {
        True ->
          expected_literal(
            value,
            unify.apply(expected, state),
            environment,
            state,
            path,
            context,
          )
          |> result.map(fn(report) {
            Inferred(
              ..report,
              state: unify.remember_expression(
                report.state,
                path,
                ast.expression_span(value),
                report.type_,
              ),
            )
          })
        False -> expression_type(value, environment, state, path, context)
      }
    None -> expression_type(value, environment, state, path, context)
  }
}

fn has_interface_view(type_: Type) -> Bool {
  case type_ {
    monotype.Nominal(_, _, monotype.InterfaceKind, _) -> True
    monotype.ListType(a) | monotype.OptionType(a) -> has_interface_view(a)
    monotype.ResultType(a, b) -> has_interface_view(a) || has_interface_view(b)
    monotype.TupleType(items) -> list.any(items, has_interface_view)
    monotype.FunctionType(_, result) -> has_interface_view(result)
    _ -> False
  }
}

fn expected_literal(
  value: ast.Expression,
  expected: Type,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  let span = ast.expression_span(value)
  case value, expected {
    ast.ListExpression(items, _), monotype.ListType(element) ->
      expected_elements(
        items,
        list.repeat(element, list.length(items)),
        expected,
        span,
        environment,
        state,
        path,
        context,
      )
    ast.TupleExpression(items, _), monotype.TupleType(types) ->
      case list.length(items) == list.length(types) {
        True ->
          expected_elements(
            items,
            types,
            expected,
            span,
            environment,
            state,
            path,
            context,
          )
        False -> expression_type(value, environment, state, path, context)
      }
    ast.ListSpread(items, tail, _), monotype.ListType(element) -> {
      use heads <- result.try(expected_elements(
        items,
        list.repeat(element, list.length(items)),
        expected,
        span,
        environment,
        state,
        path,
        context,
      ))
      use found <- result.try(expression_expected(
        tail,
        Some(expected),
        environment,
        heads.state,
        path,
        context,
      ))
      let checked =
        require(
          found,
          expected,
          span,
          ast.expression_span(tail),
          path,
          "A spread tail must be a list with compatible elements.",
        )
      Ok(Inferred(
        expected,
        checked.state,
        list.append(heads.diagnostics, checked.diagnostics),
      ))
    }
    ast.BlockExpression(block), _ ->
      block_expected(block, environment, state, path, context, Some(expected))
    ast.Match(subject, branches, span), _ ->
      match_expected(
        subject,
        branches,
        span,
        environment,
        state,
        path,
        context,
        Some(expected),
      )
    ast.AnonymousFunction(parameters, annotation, body, span),
      monotype.FunctionType(..)
    ->
      callable_expected(
        parameters,
        annotation,
        body,
        span,
        environment,
        state,
        path,
        Context(..context, actor_writes: False),
        Some(expected),
      )
    ast.Call(callee, [argument], _), _ ->
      case builtin_view(callee, expected, environment) {
        Some(input) -> {
          // Remember the actual builtin call shape for typed lowering without
          // changing the lexical binding or specialising other calls to it.
          let state =
            unify.remember_expression(
              state,
              path,
              ast.expression_span(callee),
              monotype.FunctionType([input], expected),
            )
          use found <- result.try(expression_expected(
            argument,
            Some(input),
            environment,
            state,
            path,
            context,
          ))
          let checked =
            require(
              found,
              input,
              span,
              ast.expression_span(argument),
              path,
              "The constructor value must match its expected container view.",
            )
          Ok(Inferred(expected, checked.state, checked.diagnostics))
        }
        None -> expression_type(value, environment, state, path, context)
      }
    _, _ -> expression_type(value, environment, state, path, context)
  }
}

/// A class called Some is not the Option constructor. Only the original core
/// binding, whose synthetic span is empty, may borrow this constructor context.
fn builtin_view(
  callee: ast.Expression,
  expected: Type,
  environment: Environment,
) -> Option(Type) {
  let name = case callee {
    ast.TypeName(name, _) | ast.Variable(name, _) -> Some(name)
    _ -> None
  }
  use name <- option.then(name)
  case dict.get(environment, name) {
    Ok(Binding(_, span)) ->
      case span == location.Span(location.start(), location.start()) {
        True ->
          case name, expected {
            "Some", monotype.OptionType(value) -> Some(value)
            "Ok", monotype.ResultType(value, _) -> Some(value)
            "Error", monotype.ResultType(_, error) -> Some(error)
            "echo", _ -> Some(expected)
            _, _ -> None
          }
        False -> None
      }
    _ -> None
  }
}

fn expected_elements(
  values: List(ast.Expression),
  types: List(Type),
  expected: Type,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  list.try_fold(
    list.zip(values, types),
    inferred(expected, state),
    fn(report, pair) {
      use found <- result.try(expression_expected(
        pair.0,
        Some(pair.1),
        environment,
        report.state,
        path,
        context,
      ))
      let checked =
        require(
          found,
          pair.1,
          span,
          ast.expression_span(pair.0),
          path,
          "This element must match the expected container type.",
        )
      Ok(Inferred(
        expected,
        checked.state,
        list.append(report.diagnostics, checked.diagnostics),
      ))
    },
  )
}

/// Dispatch inference by expression shape and lexical context. Compound
/// expressions carry both substitutions and diagnostics from their children.
///
/// ```text
/// #(1, True) -> #(Int, Bool)
/// ```
fn expression_inner(
  value: ast.Expression,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  case value {
    ast.IntLiteral(..) -> Ok(inferred(monotype.IntType, state))
    ast.FloatLiteral(..) -> Ok(inferred(monotype.FloatType, state))
    ast.StringLiteral(..) -> Ok(inferred(monotype.StringType, state))
    ast.BoolLiteral(..) -> Ok(inferred(monotype.BoolType, state))
    ast.NilLiteral(..) -> Ok(inferred(monotype.NilType, state))
    ast.Variable(name, span) | ast.TypeName(name, span) ->
      Ok(lookup(name, span, environment, state, path))
    ast.TupleExpression(elements, _) -> {
      use #(elements, state, diagnostics) <- result.try(infer_many(
        elements,
        environment,
        state,
        path,
        context,
      ))
      Ok(Inferred(monotype.TupleType(elements), state, diagnostics))
    }
    ast.ListExpression(elements, span) -> {
      let #(element, state) = unify.fresh(state)

      use #(found, state, diagnostics) <- result.try(infer_many(
        elements,
        environment,
        state,
        path,
        context,
      ))
      let state = join_into(element, found, span, path, state)
      let report =
        list.zip(elements, found)
        |> list.fold(Inferred(element, state, diagnostics), fn(report, pair) {
          let #(value, found) = pair
          let checked =
            require(
              Inferred(found, report.state, []),
              element,
              span,
              ast.expression_span(value),
              path,
              "All elements of a list must have the same type.",
            )
          Inferred(
            element,
            checked.state,
            list.append(report.diagnostics, checked.diagnostics),
          )
        })
      Ok(
        Inferred(
          ..report,
          type_: monotype.ListType(unify.apply(element, report.state)),
        ),
      )
    }
    // The tail contributes its element view, rather than becoming another item.
    // Joining both list views also permits an A head before a List(Base) tail.
    //
    // ```pooka
    // prepend(value: a, rest: List(a)) -> List(a) { [value, ..rest] }
    // ```
    ast.ListSpread(elements, tail, span) -> {
      use heads <- result.try(expression_type(
        ast.ListExpression(elements, span),
        environment,
        state,
        path,
        context,
      ))
      use tail_report <- result.try(expression_type(
        tail,
        environment,
        heads.state,
        path,
        context,
      ))
      let #(element, state) = unify.fresh(tail_report.state)
      let expected = monotype.ListType(element)
      let state =
        join_into(expected, [heads.type_, tail_report.type_], span, path, state)
      let heads_checked =
        require(
          Inferred(heads.type_, state, heads.diagnostics),
          expected,
          span,
          span,
          path,
          "List heads must agree with their spread tail.",
        )
      let tail_checked =
        require(
          Inferred(
            tail_report.type_,
            heads_checked.state,
            list.append(heads_checked.diagnostics, tail_report.diagnostics),
          ),
          expected,
          span,
          ast.expression_span(tail),
          path,
          "A spread tail must be a list with compatible elements.",
        )
      Ok(
        Inferred(
          ..tail_checked,
          type_: unify.apply(expected, tail_checked.state),
        ),
      )
    }
    ast.BlockExpression(block) ->
      block_type(block, environment, state, path, context)
    ast.AnonymousFunction(parameters, return_type, body, span) ->
      callable(
        parameters,
        return_type,
        body,
        span,
        environment,
        state,
        path,
        Context(..context, actor_writes: False),
      )
    ast.Call(callee, arguments, span) -> {
      use <- result.lazy_unwrap(
        enum_subject_of(callee, environment, state, path)
        |> result.map(fn(found) {
          Ok(enum_call(found.0, found.1, callee, arguments, span, state, path))
        }),
      )
      use callee_report <- result.try(expression_type(
        callee,
        environment,
        state,
        path,
        context,
      ))
      use #(argument_types, state, diagnostics) <- result.try(infer_arguments(
        arguments,
        callee_report.type_,
        environment,
        callee_report.state,
        path,
        context,
      ))
      use <- known_function_call(
        callee_report,
        ast.expression_span(callee),
        arguments,
        argument_types,
        Inferred(callee_report.type_, state, diagnostics),
        path,
      )
      let #(result_type, state) = unify.fresh(state)
      let checked =
        require(
          Inferred(
            monotype.FunctionType(argument_types, result_type),
            state,
            list.append(callee_report.diagnostics, diagnostics),
          ),
          callee_report.type_,
          ast.expression_span(callee),
          span,
          path,
          "A call must supply the parameters required by its function.",
        )
      Ok(
        Inferred(..checked, type_: case callee_report.type_, checked.type_ {
          monotype.ErrorType, _ | _, monotype.ErrorType -> monotype.ErrorType
          _, _ -> unify.apply(result_type, checked.state)
        }),
      )
    }
    ast.Unary(ast.Not, operand, span) -> {
      use found <- result.try(expression_type(
        operand,
        environment,
        state,
        path,
        context,
      ))
      Ok(require(
        found,
        monotype.BoolType,
        span,
        ast.expression_span(operand),
        path,
        "Boolean negation requires Bool.",
      ))
    }
    ast.Binary(operator, left, right, span)
      if operator == ast.And || operator == ast.Or
    -> {
      use left_report <- result.try(expression_type(
        left,
        environment,
        state,
        path,
        context,
      ))
      let left_report =
        require(
          left_report,
          monotype.BoolType,
          span,
          ast.expression_span(left),
          path,
          "Boolean operators require Bool operands.",
        )
      use right_report <- result.try(expression_type(
        right,
        environment,
        left_report.state,
        path,
        context,
      ))
      let right_report =
        require(
          right_report,
          monotype.BoolType,
          span,
          ast.expression_span(right),
          path,
          "Boolean operators require Bool operands.",
        )
      Ok(Inferred(
        monotype.BoolType,
        right_report.state,
        list.append(left_report.diagnostics, right_report.diagnostics),
      ))
    }

    ast.Binary(operator, left, right, span)
      if operator == ast.BitAnd || operator == ast.BitOr
    -> {
      let reason = "Bitwise operators require Int operands."
      use left_report <- result.try(expression_type(
        left,
        environment,
        state,
        path,
        context,
      ))
      let left_found = left_report.type_
      let left_report =
        require(
          left_report,
          monotype.IntType,
          span,
          ast.expression_span(left),
          path,
          reason,
        )
      use right_report <- result.try(expression_type(
        right,
        environment,
        left_report.state,
        path,
        context,
      ))
      let right_found = right_report.type_
      let right_report =
        require(
          right_report,
          monotype.IntType,
          span,
          ast.expression_span(right),
          path,
          reason,
        )

      let boolean =
        unify.apply(left_found, right_report.state) == monotype.BoolType
        || unify.apply(right_found, right_report.state) == monotype.BoolType
      let diagnostics =
        list.append(left_report.diagnostics, right_report.diagnostics)
      let diagnostics = case boolean, diagnostics {
        True, [first, ..rest] -> [
          diagnostic.help(first, case operator {
            ast.BitAnd -> "Boolean conjunction is written `&&`."
            _ -> "Boolean disjunction is written `||`."
          }),
          ..rest
        ]
        _, _ -> diagnostics
      }
      Ok(Inferred(monotype.IntType, right_report.state, diagnostics))
    }
    ast.Binary(operator, left, right, _span)
      if operator == ast.Equal || operator == ast.NotEqual
    -> {
      use left_report <- result.try(expression_type(
        left,
        environment,
        state,
        path,
        context,
      ))
      use right_report <- result.try(expression_type(
        right,
        environment,
        left_report.state,
        path,
        context,
      ))
      let expected = case
        unify.join(right_report.state, [left_report.type_, right_report.type_])
      {
        Ok(joined) -> joined
        Error(Nil) -> left_report.type_
      }
      let left_report =
        require(
          Inferred(..left_report, state: right_report.state),
          expected,
          ast.expression_span(left),
          ast.expression_span(left),
          path,
          "Equality operands must have compatible types.",
        )
      let right_report =
        require(
          Inferred(..right_report, state: left_report.state),
          expected,
          ast.expression_span(left),
          ast.expression_span(right),
          path,
          "Equality operands must have the same type.",
        )
      Ok(Inferred(
        monotype.BoolType,
        right_report.state,
        list.append(left_report.diagnostics, right_report.diagnostics),
      ))
    }
    ast.Unary(ast.Negate, operand, span) -> {
      use found <- result.try(expression_type(
        operand,
        environment,
        state,
        path,
        context,
      ))
      Ok(check_primitive(found, found.type_, unify.Numeric, span, path))
    }
    ast.Binary(ast.PipeOperator, left, right, span) -> {
      let call = case right {
        ast.Call(callee, arguments, _) ->
          ast.Call(callee, [left, ..arguments], span)
        _ -> ast.Call(right, [left], span)
      }
      expression_type(call, environment, state, path, context)
    }
    ast.Binary(operator, left, right, span) ->
      primitive_operator(
        operator,
        left,
        right,
        span,
        environment,
        state,
        path,
        context,
      )
    ast.TupleAccess(subject:, index:, index_span:, ..) -> {
      use found <- result.try(expression_type(
        subject,
        environment,
        state,
        path,
        context,
      ))
      let subject_type = unify.apply(found.type_, found.state)
      case subject_type {
        monotype.ErrorType -> Ok(found)
        monotype.TupleType(elements) -> {
          case list.first(list.drop(elements, index)) {
            Ok(type_) -> Ok(Inferred(type_, found.state, found.diagnostics))
            Error(_) ->
              Ok(
                Inferred(monotype.ErrorType, found.state, [
                  diagnostic.error(
                    "type.tuple_index_out_of_bounds",
                    "tuple index is out of bounds",
                  )
                    |> diagnostic.primary(
                      location.new(path, index_span),
                      "This tuple has "
                        <> int.to_string(list.length(elements))
                        <> " elements; indices start at zero.",
                    ),
                  ..found.diagnostics
                ]),
              )
          }
        }
        _ ->
          Ok(
            Inferred(monotype.ErrorType, found.state, [
              diagnostic.error(
                "type.invalid_tuple_subject",
                "tuple projection requires a tuple",
              )
                |> diagnostic.primary(
                  location.new(path, ast.expression_span(subject)),
                  "The receiver must have a known tuple type.",
                )
                |> diagnostic.help(
                  "If its type cannot be inferred, annotate the parameter with its tuple type.",
                ),
              ..found.diagnostics
            ]),
          )
      }
    }
    ast.FieldAccess(ast.SuperExpression(_), name, span) ->
      super_member(name, span, state, path, context)

    ast.FieldAccess(subject, name, span) -> {
      use <- result.lazy_unwrap(
        enum_subject(subject, environment, state, path)
        |> result.map(fn(enum) { Ok(enum_variant(enum, name, state, path)) }),
      )

      use <- result.lazy_unwrap(
        enum_through_module(subject, name, environment, state, path)
        |> result.map(fn(identity) {
          Ok(
            Inferred(monotype.ErrorType, state, [
              enum_as_value(identity, span, state, path),
            ]),
          )
        }),
      )
      let class = case subject, name.name {
        ast.TypeName(class, _), "new" ->
          unify.named_class(state, path, "", class)
        ast.FieldAccess(ast.Variable(alias, _), class, _), "new" ->
          case dict.get(environment, alias) {
            Ok(ModuleBinding(..)) ->
              unify.named_class(state, path, alias, class.name)
            _ -> Error(Nil)
          }
        ast.Variable(alias, _), _ ->
          case dict.get(environment, alias) {
            Ok(ModuleBinding(..)) ->
              unify.named_class(state, path, alias, name.name)
            _ -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
      case class {
        Ok(class) ->
          Ok(class_constructor(nominal.identity(class), span, state, path))
        Error(Nil) ->
          field_access(subject, name, span, environment, state, path, context)
      }
    }
    ast.SelfExpression(span) ->
      case context.constructing {
        Some(identity) ->
          case unify.class(state, identity) {
            Ok(class) -> Ok(inferred(nominal.type_(class), state))
            Error(Nil) ->
              Error(Unsupported(span, "unknown constructor receiver"))
          }
        None -> Error(Unsupported(span, "self outside construction"))
      }
    ast.Assignment(ast.AssignVariable(name), operator, value, span) ->
      actor_assignment(
        name,
        operator,
        value,
        span,
        environment,
        state,
        path,
        context,
      )
    ast.Assignment(target, ast.Assign, value, span) ->
      constructor_assignment(
        target,
        value,
        span,
        environment,
        state,
        path,
        context,
      )
    ast.SuperExpression(span) | ast.Assignment(span:, ..) ->
      Error(Unsupported(span, "superclass and actor assignment inference"))
    ast.Match(subject, branches, span) ->
      match_expected(
        subject,
        branches,
        span,
        environment,
        state,
        path,
        context,
        None,
      )
    ast.Panic(message:, span:) | ast.Todo(message:, span:) -> {
      use checked <- result.try(check_message(
        message,
        environment,
        state,
        path,
        context,
        span,
      ))
      let #(bottom, state) = unify.fresh(checked.state)
      Ok(Inferred(bottom, state, checked.diagnostics))
    }
    ast.Assert(condition, message, span) -> {
      use condition <- result.try(expression_type(
        condition,
        environment,
        state,
        path,
        context,
      ))
      let condition =
        require(
          condition,
          monotype.BoolType,
          span,
          span,
          path,
          "An assertion condition must evaluate to Bool.",
        )
      use message <- result.try(check_message(
        message,
        environment,
        condition.state,
        path,
        context,
        span,
      ))
      Ok(Inferred(
        monotype.NilType,
        message.state,
        list.append(condition.diagnostics, message.diagnostics),
      ))
    }
    ast.Propagate(operand, span) -> {
      use operand <- result.try(expression_type(
        operand,
        environment,
        state,
        path,
        context,
      ))
      let #(success, state) = unify.fresh(operand.state)
      let #(error, state) = unify.fresh(state)
      let operand =
        require(
          Inferred(..operand, state:),
          monotype.ResultType(success, error),
          span,
          span,
          path,
          "Postfix `?` only propagates a core Result value.",
        )
      case operand.type_, context.returns, context.region {
        monotype.ErrorType, _, _ -> Ok(operand)
        _, Some(return_type), Ordinary -> {
          let #(returned_success, state) = unify.fresh(operand.state)
          let result =
            require(
              Inferred(return_type, state, operand.diagnostics),
              monotype.ResultType(returned_success, error),
              span,
              span,
              path,
              "The enclosing function must return Result with the same error type.",
            )
          Ok(
            Inferred(..result, type_: case result.type_ {
              monotype.ErrorType -> monotype.ErrorType
              _ -> unify.apply(success, result.state)
            }),
          )
        }
        _, _, _ ->
          Ok(invalid_context(
            operand,
            span,
            path,
            "Result propagation requires an enclosing function and cannot occur in a match guard.",
          ))
      }
    }
    ast.Loop(None, body, span) -> {
      let #(loop_type, state) = unify.fresh(state)
      use report <- result.try(block_type(
        body,
        environment,
        state,
        path,
        Context(..context, loop: Some(loop_type)),
      ))
      Ok(finish_loop(report, loop_type, span, path, False))
    }
    ast.Loop(Some(iteration), body, span) ->
      infer_iteration(iteration, body, span, environment, state, path, context)
    ast.Break(value, span) -> {
      use value <- result.try(case value {
        None -> Ok(inferred(monotype.NilType, state))
        Some(value) -> expression_type(value, environment, state, path, context)
      })
      let checked = case context.loop {
        None ->
          invalid_context(
            value,
            span,
            path,
            "A break expression needs a loop in the same callable.",
          )
        Some(loop_type) ->
          Inferred(
            ..value,
            state: unify.remember_break(
              value.state,
              loop_type,
              value.type_,
              span,
            ),
          )
      }
      let #(bottom, state) = unify.fresh(checked.state)
      Ok(Inferred(bottom, state, checked.diagnostics))
    }
    ast.Continue(span) -> {
      let #(bottom, state) = unify.fresh(state)
      let value = inferred(bottom, state)
      Ok(case context.loop {
        Some(_) -> value
        None ->
          invalid_context(
            value,
            span,
            path,
            "A continue expression needs a loop in the same callable.",
          )
      })
    }
    ast.BitArrayExpression(segments, _) ->
      list.try_fold(
        segments,
        inferred(monotype.BitArrayType, state),
        fn(report, segment) {
          use options <- result.try(
            bit_array.analyze(segment.options, path)
            |> result.map_error(fn(error) {
              Unsupported(error.span, error.feature)
            }),
          )
          use value <- result.try(expression_type(
            segment.value,
            environment,
            report.state,
            path,
            context,
          ))
          let value =
            require(
              value,
              options.value_type,
              segment.span,
              ast.expression_span(segment.value),
              path,
              "A bit-array segment value must match its representation.",
            )
          use sizes <- result.try(segment_sizes(
            options.sizes,
            environment,
            value.state,
            path,
            context,
          ))
          Ok(Inferred(
            monotype.BitArrayType,
            sizes.state,
            list.flatten([
              report.diagnostics,
              options.diagnostics,
              case value.type_, diagnostic.has_errors(value.diagnostics) {
                monotype.ErrorType, _ | _, True -> []
                _, False ->
                  bit_array_layout.construction_layout(
                    segment.value,
                    segment.options,
                    options,
                    segment.span,
                    path,
                  )
              },
              value.diagnostics,
              sizes.diagnostics,
            ]),
          ))
        },
      )
  }
}

/// Collect compatible argument views before checking contextual callbacks,
/// then retain the normal left-to-right diagnostic pass. Fresh invocation
/// variables can share a common base without changing captured variables.
///
/// ```text
/// apply(User("Ada"), fn(user) { user.name }) checks the field with user: User
/// ```
fn infer_arguments(
  values: List(ast.Expression),
  callee: Type,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(#(List(Type), unify.State, List(Diagnostic)), Unsupported) {
  // The caller handles arity diagnostics even when there are no arguments.
  use <- bool.lazy_guard(values == [], fn() { Ok(#([], state, [])) })
  let callee = unify.apply(callee, state)
  let parameters = case callee {
    monotype.FunctionType(parameters, _) -> parameters
    _ -> []
  }
  case list.length(parameters) == list.length(values) {
    True -> {
      let variables = monotype.variables(callee)
      let eligible = case set.is_empty(variables) {
        True -> variables
        False -> {
          let captured =
            environment_schemes(environment)
            |> list.fold(set.new(), fn(found, value) {
              set.union(found, scheme.free_variables(value, state))
            })
          set.difference(variables, captured)
        }
      }
      let #(known, state) =
        argument_shapes(values, environment, state, path, context)
      let bounds =
        list.index_map(list.zip(parameters, values), fn(pair, index) {
          dict.get(known, index)
          |> result.map(fn(found) {
            call_constraints.Argument(
              pair.0,
              found.0,
              ast.expression_span(pair.1),
            )
          })
        })
        |> list.filter_map(fn(value) { value })
      let state = call_constraints.seed(bounds, eligible, state, path)
      use #(types, state, diagnostics) <- result.try(
        list.try_fold(
          list.index_map(list.zip(values, parameters), fn(value, index) {
            #(value, index)
          }),
          #([], state, []),
          fn(acc, pair) {
            let #(types, state, diagnostics) = acc
            let #(#(value, expected), index) = pair
            use found <- result.try(case value {
              ast.AnonymousFunction(parameters, annotation, body, span) ->
                callable_expected(
                  parameters,
                  annotation,
                  body,
                  span,
                  environment,
                  state,
                  path,
                  Context(..context, actor_writes: False),
                  Some(expected),
                )
              _ ->
                case dict.get(known, index) {
                  Ok(#(type_, diagnostics)) ->
                    Ok(Inferred(type_, state, diagnostics))
                  Error(_) ->
                    expression_expected(
                      value,
                      Some(expected),
                      environment,
                      state,
                      path,
                      context,
                    )
                }
            })
            let state = case
              unify.unify(
                found.type_,
                expected,
                unify.Origin(
                  location.new(path, ast.expression_span(value)),
                  location.new(path, ast.expression_span(value)),
                  "A call argument supplies its parameter type.",
                ),
                found.state,
              )
            {
              Ok(state) -> state
              Error(_) -> found.state
            }
            Ok(#(
              [found.type_, ..types],
              state,
              list.append(diagnostics, found.diagnostics),
            ))
          },
        ),
      )
      Ok(#(list.reverse(types), state, diagnostics))
    }
    False -> infer_many(values, environment, state, path, context)
  }
}

/// Read argument shapes before contextual callback bodies. A failed speculative
/// lookup is deferred to the normal left-to-right pass, which keeps its precise
/// diagnostics and can use constraints established by an earlier callback.
///
/// ```text
/// start(fn(mailbox) { ... }, handle_clock) seeds Clock before checking the body
/// ```
fn argument_shapes(
  values: List(ast.Expression),
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> #(Dict(Int, #(Type, List(Diagnostic))), unify.State) {
  list.index_fold(values, #(dict.new(), state), fn(acc, value, index) {
    let #(known, state) = acc
    case value {
      ast.AnonymousFunction(parameters, annotation, _, _) ->
        case
          callback_shape(parameters, annotation, state, context.generics, path)
        {
          Ok(#(type_, state)) -> #(
            dict.insert(known, index, #(type_, [])),
            state,
          )
          Error(_) -> acc
        }
      _ ->
        case expression_type(value, environment, state, path, context) {
          Ok(found) ->
            case diagnostic.has_errors(found.diagnostics) {
              False -> #(
                dict.insert(known, index, #(found.type_, found.diagnostics)),
                found.state,
              )
              True -> acc
            }
          Error(_) -> acc
        }
    }
  })
}

fn callback_shape(
  parameters: List(ast.Parameter),
  annotation: Option(ast.TypeAnnotation),
  state: unify.State,
  generics: Dict(String, Type),
  path: String,
) -> Result(#(Type, unify.State), Nil) {
  use types <- result.try(
    list.try_map(parameters, fn(parameter) {
      use annotation <- result.try(option.to_result(parameter.annotation, Nil))
      annotation_type(annotation, generics, state, path)
      |> result.map_error(fn(_) { Nil })
    }),
  )
  use #(returned, state) <- result.try(case annotation {
    None -> Ok(unify.fresh(state))
    Some(annotation) ->
      annotation_type(annotation, generics, state, path)
      |> result.map(fn(value) { #(value, state) })
      |> result.map_error(fn(_) { Nil })
  })
  Ok(#(monotype.FunctionType(types, returned), state))
}

/// Infer a sequence without an expected parameter list, retaining source order
/// and accumulated diagnostics.
///
/// ```text
/// tuple children 1, True -> [Int, Bool]
/// ```
fn infer_many(
  values: List(ast.Expression),
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(#(List(Type), unify.State, List(Diagnostic)), Unsupported) {
  use #(types, state, diagnostics) <- result.try(
    list.try_fold(values, #([], state, []), fn(acc, value) {
      let #(types, state, diagnostics) = acc
      use found <- result.try(expression_type(
        value,
        environment,
        state,
        path,
        context,
      ))
      Ok(#(
        [found.type_, ..types],
        found.state,
        list.append(diagnostics, found.diagnostics),
      ))
    }),
  )
  Ok(#(list.reverse(types), state, diagnostics))
}

/// Create local bindings for parameters, interpreting written annotations under
/// the current generic environment.
///
/// ```text
/// parameter value: Int binds value monomorphically as Int inside the callable
/// ```
fn parameters_type(
  parameters: List(ast.Parameter),
  environment: Environment,
  state: unify.State,
  generics: Dict(String, Type),
  path: String,
) -> Result(#(List(Type), Environment, unify.State), Unsupported) {
  use #(types, locals, state) <- result.try(
    list.try_fold(parameters, #([], environment, state), fn(acc, parameter) {
      let #(types, locals, state) = acc
      use #(type_, state) <- result.try(case parameter.annotation {
        None -> Ok(unify.fresh(state))
        Some(annotation) ->
          annotation_type(annotation, generics, state, path)
          |> result.map(fn(type_) { #(type_, state) })
      })
      let locals = case parameter.name {
        ast.DiscardedParameter -> locals
        ast.NamedParameter(name) ->
          dict.insert(
            locals,
            name,
            Binding(scheme.monomorphic(type_), parameter.span),
          )
      }
      Ok(#([type_, ..types], locals, state))
    }),
  )
  Ok(#(list.reverse(types), locals, state))
}

/// Infer statements in a local environment, letting each binding constrain later
/// statements and using the final expression as the block result.
///
/// ```text
/// let n = 1; n + 2 -> Int (statement sequence shown schematically)
/// ```
fn block_type(
  block: ast.Block,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  block_expected(block, environment, state, path, context, None)
}

fn block_expected(
  block: ast.Block,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
  expected: Option(Type),
) -> Result(Inferred, Unsupported) {
  let last_index = list.length(block.statements) - 1
  use #(report, _) <- result.try(
    list.try_fold(
      list.index_map(block.statements, fn(statement, index) {
        #(statement, index == last_index)
      }),
      #(inferred(monotype.NilType, state), environment),
      fn(acc, statement) {
        let #(previous, environment) = acc
        let #(statement, last) = statement
        case statement {
          ast.ExpressionStatement(value) -> {
            use found <- result.try(expression_expected(
              value,
              case last {
                True -> expected
                False -> None
              },
              environment,
              previous.state,
              path,
              context,
            ))
            Ok(#(
              Inferred(
                ..found,
                diagnostics: list.append(
                  previous.diagnostics,
                  found.diagnostics,
                ),
              ),
              environment,
            ))
          }
          ast.LetStatement(pattern:, annotation:, value:, ..) ->
            binding_statement(
              pattern,
              annotation,
              value,
              None,
              environment,
              previous,
              path,
              context,
            )
          ast.LetAssertStatement(pattern:, annotation:, value:, message:, ..) ->
            binding_statement(
              pattern,
              annotation,
              value,
              message,
              environment,
              previous,
              path,
              context,
            )
        }
      },
    ),
  )
  Ok(Inferred(..report, type_: unify.apply(report.type_, report.state)))
}

/// Resolve a written annotation to its monotype, respecting generic variables and
/// qualified nominal identities.
///
/// ```text
/// List(a) under a := Int -> List(Int)
/// ```
pub fn annotation_type(
  annotation: ast.TypeAnnotation,
  generics: Dict(String, Type),
  state: unify.State,
  path: String,
) -> Result(Type, Unsupported) {
  case annotation {
    ast.NamedType(None, name, arguments, span) -> {
      use arguments <- result.try(
        list.try_map(arguments, annotation_type(_, generics, state, path)),
      )
      case name, arguments {
        "Int", [] -> Ok(monotype.IntType)
        "Float", [] -> Ok(monotype.FloatType)
        "String", [] -> Ok(monotype.StringType)
        "UtfCodepoint", [] -> Ok(bit_array.codepoint_type())
        "Bool", [] -> Ok(monotype.BoolType)
        "Nil", [] -> Ok(monotype.NilType)
        "BitArray", [] -> Ok(monotype.BitArrayType)
        "Pid", [] -> Ok(monotype.PidType)
        "List", [value] -> Ok(monotype.ListType(value))
        "Option", [value] -> Ok(monotype.OptionType(value))
        "Result", [value, error] -> Ok(monotype.ResultType(value, error))
        _, _ -> named_annotation("", name, arguments, span, state, path)
      }
    }
    ast.TupleType(elements, _) ->
      list.try_map(elements, annotation_type(_, generics, state, path))
      |> result.map(monotype.TupleType)
    ast.FunctionType(parameters, result, _) -> {
      use parameters <- result.try(
        list.try_map(parameters, annotation_type(_, generics, state, path)),
      )
      use result <- result.try(annotation_type(result, generics, state, path))
      Ok(monotype.FunctionType(parameters, result))
    }
    ast.TypeVariable(name, span) ->
      dict.get(generics, name)
      |> result.map_error(fn(_) {
        Unsupported(span, "unbound generic annotation")
      })
    ast.NamedType(Some(qualifier), name, arguments, span) -> {
      use arguments <- result.try(
        list.try_map(arguments, annotation_type(_, generics, state, path)),
      )
      named_annotation(qualifier, name, arguments, span, state, path)
    }
  }
}

/// Infer a named function with the core environment and a fresh callable
/// boundary.
///
/// ```text
/// identity(value: a) -> a { value } preserves its universal promise
/// ```
pub fn infer_function(
  function: ast.Function,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  let #(core, state) = core_environment(state)
  infer_function_with_core(function, dict.merge(core, environment), state, path)
}

/// Infer a function with the built-ins already in its module environment.
pub fn infer_function_with_core(
  function: ast.Function,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  callable(
    function.parameters,
    function.return_type,
    function.body,
    function.span,
    environment,
    state,
    path,
    Context(None, None, Ordinary, dict.new(), None, False),
  )
}

/// Infer primitive operator operands and result types. Division permits mixed
/// numeric operands and always returns Float, so its type never depends on
/// whether a particular quotient happens to be whole.
///
/// ```text
/// 5 / 2 -> Float 2.5; 4 / 2 -> Float 2.0; 1 + 2.0 remains invalid
/// ```
fn primitive_operator(
  operator: ast.BinaryOperator,
  left: ast.Expression,
  right: ast.Expression,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  use first <- result.try(expression_type(
    left,
    environment,
    state,
    path,
    context,
  ))
  use second <- result.try(expression_type(
    right,
    environment,
    first.state,
    path,
    context,
  ))
  let mixed_division = case
    operator,
    unify.apply(first.type_, second.state),
    unify.apply(second.type_, second.state)
  {
    ast.Divide, monotype.FloatType, monotype.IntType
    | ast.Divide, monotype.IntType, monotype.FloatType
    -> True
    _, _, _ -> False
  }
  let second = case mixed_division {
    True -> second
    False ->
      require(
        second,
        first.type_,
        ast.expression_span(left),
        ast.expression_span(right),
        path,
        "Operator operands must have the same type; numeric conversion must be explicit.",
      )
  }
  let report =
    Inferred(
      monotype.ErrorType,
      second.state,
      list.append(first.diagnostics, second.diagnostics),
    )
  case unify.apply(first.type_, second.state), second.type_ {
    monotype.ErrorType, _ | _, monotype.ErrorType -> Ok(report)
    operand, _ -> {
      let result_type = case operator {
        ast.Divide -> monotype.FloatType
        ast.Less | ast.LessOrEqual | ast.Greater | ast.GreaterOrEqual ->
          monotype.BoolType
        _ -> operand
      }
      let kind = case operator {
        ast.Add -> unify.Addable
        _ -> unify.Numeric
      }
      Ok(check_primitive(
        Inferred(..report, type_: result_type),
        operand,
        kind,
        span,
        path,
      ))
    }
  }
}

/// Record the primitive domain a resolved or unresolved operand must support.
///
/// ```text
/// Bool used for subtraction -> invalid Numeric operand
/// ```
fn check_primitive(
  report: Inferred,
  operand: Type,
  kind: unify.PrimitiveKind,
  span: Span,
  path: String,
) -> Inferred {
  case unify.apply(operand, report.state) {
    monotype.ErrorType -> report
    _ -> {
      let at = location.new(path, span)
      let state =
        unify.require_primitive(
          report.state,
          operand,
          kind,
          unify.Origin(
            at,
            at,
            "The operand must support this primitive operation.",
          ),
        )
      let #(state, errors) = unify.settle_primitives(state, set.new())
      Inferred(
        case diagnostic.has_errors(errors) {
          True -> monotype.ErrorType
          False -> report.type_
        },
        state,
        list.append(report.diagnostics, errors),
      )
    }
  }
}

/// Introduce the compiler's actual builtins, including echo and Result/Option
/// construction. IO remains a library concern.
///
/// ```text
/// echo has identity-like value flow and prints through the runtime helper
/// ```
pub fn core_environment(state: unify.State) -> #(Environment, unify.State) {
  let assert #(monotype.Variable(first), state) = unify.fresh(state)
  let assert #(monotype.Variable(second), state) = unify.fresh(state)
  let a = monotype.Variable(first)
  let b = monotype.Variable(second)
  let at = location.Span(location.start(), location.start())
  // Each built-in quantifies its own fresh variables. No surrounding scope
  // can capture them, so use the known quantifiers directly.
  let binding = fn(body, variables) {
    Binding(scheme.quantified(body, variables), at)
  }
  let values = [
    #("echo", binding(monotype.FunctionType([a], a), [first])),
    #(
      "Some",
      binding(monotype.FunctionType([a], monotype.OptionType(a)), [first]),
    ),
    #("None", binding(monotype.OptionType(a), [first])),
    #(
      "Ok",
      binding(monotype.FunctionType([a], monotype.ResultType(a, b)), [
        first,
        second,
      ]),
    ),
    #(
      "Error",
      binding(monotype.FunctionType([b], monotype.ResultType(a, b)), [
        first,
        second,
      ]),
    ),
  ]
  #(dict.from_list(values), state)
}

type PatternReport {
  PatternReport(
    environment: Environment,
    state: unify.State,
    diagnostics: List(Diagnostic),
    matched: Option(Type),
  )
}

/// Refine a matched subject within the selected branch using its successful
/// constructor pattern.
///
/// ```text
/// subject: Ref; branch Tmp(id) -> subject has Tmp members in that branch
/// ```
fn narrow_subject(
  subject: ast.Expression,
  pattern: ast.Pattern,
  report: PatternReport,
) -> Environment {
  case subject, report.matched, diagnostic.has_errors(report.diagnostics) {
    ast.Variable(name, _), Some(matched), False -> {
      case
        list.any(ast.pattern_bindings(pattern), fn(binding) {
          binding.name == name
        })
      {
        True -> report.environment
        False ->
          case dict.get(report.environment, name) {
            Ok(Binding(_, span)) ->
              dict.insert(
                report.environment,
                name,
                Binding(
                  scheme.monomorphic(unify.apply(matched, report.state)),
                  span,
                ),
              )
            _ -> report.environment
          }
      }
    }
    _, _, _ -> report.environment
  }
}

/// Prevent hidden existential type arguments introduced by a class pattern from
/// escaping their safe branch scope.
///
/// ```text
/// a value with an unknown class argument cannot make that argument a public result type
/// ```
fn reject_pattern_escape(
  pattern: PatternReport,
  environment: Environment,
  subject: Type,
  before: unify.State,
  body: Inferred,
  context: Context,
  path: String,
  branch: ast.Branch,
) -> Inferred {
  let outer = generalization_environment(environment, context)
  let known =
    list.fold(
      outer,
      monotype.rigids(unify.apply(subject, before)),
      fn(found, value) {
        set.union(found, scheme.rigid_variables(value, before))
      },
    )
  let matched = case pattern.matched {
    Some(type_) -> monotype.rigids(unify.apply(type_, pattern.state))
    None -> set.new()
  }
  let introduced =
    list.fold(
      environment_schemes(pattern.environment),
      matched,
      fn(found, value) {
        set.union(found, scheme.rigid_variables(value, pattern.state))
      },
    )
    |> set.difference(known)

  let body = case
    set.size(set.intersection(
      introduced,
      monotype.rigids(unify.apply(body.type_, body.state)),
    ))
    > 0
  {
    False -> body
    True -> {
      let candidates = [
        subject,
        ..case context.returns {
          Some(type_) -> [type_]
          None -> []
        }
      ]
      list.find_map(candidates, fn(candidate) {
        let candidate = unify.apply(candidate, body.state)
        case candidate {
          monotype.Nominal(..) -> {
            case
              set.size(set.intersection(introduced, monotype.rigids(candidate)))
              == 0
            {
              False -> Error(Nil)
              True ->
                unify.subsume(
                  candidate,
                  body.type_,
                  unify.Origin(
                    location.new(path, branch.span),
                    location.new(path, ast.expression_span(branch.body)),
                    "A known interface or ancestor can hide a pattern's existential arguments.",
                  ),
                  body.state,
                )
                |> result.map(fn(state) {
                  Inferred(..body, type_: candidate, state:)
                })
                |> result.map_error(fn(_) { Nil })
            }
          }
          _ -> Error(Nil)
        }
      })
      |> result.unwrap(body)
    }
  }
  let break_rigids = case context.loop {
    None -> set.new()
    Some(loop) ->
      list.fold(
        unify.loop_breaks(body.state, loop),
        set.new(),
        fn(found, value) {
          set.union(found, monotype.rigids(unify.apply(value.0, body.state)))
        },
      )
  }
  let escaped =
    list.fold(
      outer,
      set.union(
        break_rigids,
        monotype.rigids(unify.apply(body.type_, body.state)),
      ),
      fn(found, value) {
        set.union(found, scheme.rigid_variables(value, body.state))
      },
    )
    |> set.intersection(introduced)
  case set.size(escaped) > 0 {
    False -> body
    True ->
      Inferred(
        ..body,
        type_: monotype.ErrorType,
        diagnostics: list.append(body.diagnostics, [
          diagnostic.error(
            "type.pattern_type_escape",
            "hidden pattern type escapes its branch",
          )
          |> diagnostic.primary(
            location.new(path, ast.expression_span(branch.body)),
            "this value exposes a type argument hidden by the matched subject",
          )
          |> diagnostic.secondary(
            location.new(path, ast.pattern_span(branch.pattern)),
            "the concrete pattern introduces the hidden type",
          )
          |> diagnostic.help(
            "Return a value whose type is known outside this branch, such as the declared interface.",
          ),
        ]),
      )
  }
}

/// Check the pattern's shape against its subject and bind extracted values
/// locally. Every declared class field must appear in declaration order.
///
/// ```text
/// Box(value) against Box(Int) -> local value: Int
/// ```
fn bind_pattern(
  pattern: ast.Pattern,
  subject: Type,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(PatternReport, Unsupported) {
  case pattern {
    ast.AlternativePattern(values, span) ->
      bind_alternatives(values, span, subject, environment, state, path)
    ast.VariablePattern(name, span) ->
      Ok(PatternReport(
        dict.insert(
          environment,
          name,
          Binding(scheme.monomorphic(subject), span),
        ),
        state,
        [],
        None,
      ))
    ast.DiscardPattern(_) -> Ok(PatternReport(environment, state, [], None))
    ast.IntPattern(..) ->
      literal_pattern(
        pattern,
        subject,
        monotype.IntType,
        environment,
        state,
        path,
      )
    ast.FloatPattern(..) ->
      literal_pattern(
        pattern,
        subject,
        monotype.FloatType,
        environment,
        state,
        path,
      )
    ast.StringPattern(..) ->
      literal_pattern(
        pattern,
        subject,
        monotype.StringType,
        environment,
        state,
        path,
      )
    ast.BoolPattern(..) ->
      literal_pattern(
        pattern,
        subject,
        monotype.BoolType,
        environment,
        state,
        path,
      )
    ast.NilPattern(..) ->
      literal_pattern(
        pattern,
        subject,
        monotype.NilType,
        environment,
        state,
        path,
      )
    ast.TuplePattern(elements, span) -> {
      let #(types, state) =
        list.fold(elements, #([], state), fn(acc, _) {
          let #(types, state) = acc
          let #(type_, state) = unify.fresh(state)
          #([type_, ..types], state)
        })
      let types = list.reverse(types)
      let checked =
        require(
          inferred(subject, state),
          monotype.TupleType(types),
          span,
          span,
          path,
          "The pattern must match the subject's tuple type.",
        )
      let types = case checked.type_ {
        monotype.ErrorType -> list.map(types, fn(_) { monotype.ErrorType })
        _ -> types
      }
      bind_elements(elements, types, environment, checked.state, path)
      |> result.map(fn(bound) {
        PatternReport(
          ..bound,
          diagnostics: list.append(checked.diagnostics, bound.diagnostics),
        )
      })
    }
    ast.ListPattern(elements, tail, span) -> {
      let #(element, state) = unify.fresh(state)
      let checked =
        require(
          inferred(subject, state),
          monotype.ListType(element),
          span,
          span,
          path,
          "A list pattern must match a List value.",
        )
      let element = case checked.type_ {
        monotype.ErrorType -> monotype.ErrorType
        _ -> element
      }
      use bound <- result.try(bind_elements(
        elements,
        list.map(elements, fn(_) { element }),
        environment,
        checked.state,
        path,
      ))
      let locals = case tail {
        Some(ast.BoundTail(name, span)) ->
          dict.insert(
            bound.environment,
            name,
            Binding(scheme.monomorphic(monotype.ListType(element)), span),
          )
        Some(ast.IgnoredTail(_)) | None -> bound.environment
      }
      Ok(PatternReport(
        locals,
        bound.state,
        list.append(checked.diagnostics, bound.diagnostics),
        None,
      ))
    }
    ast.EnumPattern(module, enum_name, variant, span) ->
      Ok(enum_pattern(
        option.unwrap(module, ""),
        enum_name,
        variant,
        span,
        subject,
        environment,
        state,
        path,
      ))
    ast.ConstructorPattern(None, name, arguments, span)
      if name == "Some" || name == "None" || name == "Ok" || name == "Error"
    -> {
      let constructor = lookup(name, span, environment, state, path)
      let #(parameters, result_type) = case constructor.type_ {
        monotype.FunctionType(parameters, result_type) -> #(
          parameters,
          result_type,
        )
        value -> #([], value)
      }
      let checked =
        require(
          inferred(subject, constructor.state),
          result_type,
          span,
          span,
          path,
          "The constructor pattern must match the subject's type.",
        )
      let arity = case list.length(parameters) == list.length(arguments) {
        True -> []
        False -> [
          diagnostic.error(
            "type.pattern_arity",
            "wrong number of constructor pattern fields",
          )
          |> diagnostic.primary(
            location.new(path, span),
            "the pattern has the wrong number of fields",
          )
          |> diagnostic.conclusion(
            "This constructor pattern requires "
            <> int.to_string(list.length(parameters))
            <> " field patterns.",
          ),
        ]
      }
      let parameters = case arity, checked.type_ {
        [], monotype.ErrorType ->
          list.map(arguments, fn(_) { monotype.ErrorType })
        [], _ -> parameters
        _, _ -> list.map(arguments, fn(_) { monotype.ErrorType })
      }
      bind_elements(arguments, parameters, environment, checked.state, path)
      |> result.map(fn(bound) {
        PatternReport(
          ..bound,
          diagnostics: list.flatten([
            constructor.diagnostics,
            checked.diagnostics,
            arity,
            bound.diagnostics,
          ]),
        )
      })
    }
    ast.ConstructorPattern(qualifier, name, arguments, span) -> {
      use class <- result.try(
        unify.named_class(
          state,
          path,
          case qualifier {
            Some(value) -> value
            None -> ""
          },
          name,
        )
        |> result.map_error(fn(_) { Unsupported(span, "unknown class pattern") }),
      )
      use <- bool.lazy_guard(class.actor, fn() {
        bind_elements(
          arguments,
          list.repeat(monotype.ErrorType, list.length(arguments)),
          environment,
          state,
          path,
        )
        |> result.map(fn(bound) {
          PatternReport(..bound, diagnostics: [
            diagnostic.error(
              "type.actor_pattern",
              "actor references cannot be destructured",
            )
              |> diagnostic.primary(
                location.new(path, span),
                "An actor reference exposes its protocol, never its state.",
              ),
            ..bound.diagnostics
          ])
        })
      })
      let #(type_arguments, state) =
        fresh_types(list.length(class.parameters), state)
      let expected =
        monotype.Nominal(
          class.module,
          class.source.name.name,
          monotype.ClassKind,
          type_arguments,
        )

      let state = case
        unify.apply(subject, state),
        unify.in_hierarchy(state, class)
      {
        monotype.Variable(_), True -> {
          let root = case
            list.last(unify.ancestors(state, nominal.identity(class)))
          {
            Ok(root) -> root
            Error(Nil) -> nominal.identity(class)
          }
          case unify.upcast(state, expected, root) {
            Ok(root_type) ->
              case
                unify.unify(
                  subject,
                  root_type,
                  unify.Origin(
                    location.new(path, span),
                    location.new(path, span),
                    "A class pattern determines the matched type.",
                  ),
                  state,
                )
              {
                Ok(state) -> state
                Error(_) -> state
              }
            Error(Nil) -> state
          }
        }
        _, _ -> state
      }
      let checked =
        require(
          inferred(expected, state),
          subject,
          span,
          span,
          path,
          "A class pattern must match its subject type or a subclass of it.",
        )

      let visible = monotype.variables(unify.apply(subject, checked.state))
      let hidden =
        set.difference(
          monotype.variables(unify.apply(expected, checked.state)),
          visible,
        )
      let sealed_state =
        list.fold(set.to_list(hidden), checked.state, fn(state, id) {
          let #(_, rigid, state) = unify.fresh_rigid("hidden", state)
          unify.unify(
            monotype.Variable(id),
            rigid,
            unify.Origin(
              location.new(path, span),
              location.new(path, span),
              "A class pattern cannot choose a type argument hidden by its subject.",
            ),
            state,
          )
          |> result.unwrap(state)
        })
      let checked = Inferred(..checked, state: sealed_state)

      let exposed =
        list.zip(class.fields, arguments)
        |> list.filter(fn(pair) {
          let #(field, argument) = pair
          string.starts_with(field.name.name, "_")
          && unify.owner(state) != Some(field.owner)
          && case argument {
            ast.DiscardPattern(_) -> False
            _ -> True
          }
        })
      let issues = case
        exposed,
        list.length(arguments) == list.length(class.fields)
      {
        [#(field, argument), ..], _ -> [
          diagnostic.error(
            "type.private_pattern_field",
            "class pattern exposes a private field",
          )
          |> diagnostic.primary(
            location.new(path, ast.pattern_span(argument)),
            "`"
              <> field.name.name
              <> "` is private to `"
              <> field.owner.1
              <> "`",
          )
          |> diagnostic.conclusion(
            "Use the bare `_` wildcard for a private field outside its class.",
          ),
        ]
        [], False -> [
          diagnostic.error(
            "type.pattern_arity",
            "wrong number of class pattern fields",
          )
          |> diagnostic.primary(
            location.new(path, span),
            "the pattern must contain every class field in declaration order",
          ),
        ]
        [], True -> []
      }
      let fields = case issues, checked.type_ {
        [], monotype.ErrorType ->
          list.repeat(monotype.ErrorType, list.length(arguments))
        [], _ ->
          list.map(class.fields, fn(field) {
            nominal.instantiate(
              unify.apply(field.type_, checked.state),
              class,
              type_arguments,
            )
          })
        _, _ -> list.repeat(monotype.ErrorType, list.length(arguments))
      }
      bind_elements(arguments, fields, environment, checked.state, path)
      |> result.map(fn(bound) {
        PatternReport(
          ..bound,
          matched: Some(expected),
          diagnostics: list.flatten([
            checked.diagnostics,
            issues,
            bound.diagnostics,
          ]),
        )
      })
    }
    ast.BitArrayPattern(segments, span) -> {
      let subject =
        require(
          inferred(subject, state),
          monotype.BitArrayType,
          span,
          span,
          path,
          "A bit-array pattern must match BitArray.",
        )
      list.try_fold(
        segments,
        PatternReport(
          environment,
          subject.state,
          list.append(
            subject.diagnostics,
            bit_array_layout.pattern_layout(segments, path),
          ),
          None,
        ),
        fn(report, segment) {
          use options <- result.try(
            bit_array.analyze(segment.options, path)
            |> result.map_error(fn(error) {
              Unsupported(error.span, error.feature)
            }),
          )
          use Nil <- result.try(case options.kind, segment.value {
            bit_array.Text(_), ast.StringPattern(..) -> Ok(Nil)
            bit_array.Text(_), _ ->
              Error(Unsupported(
                segment.span,
                "non-literal UTF text pattern segments",
              ))
            _, _ -> Ok(Nil)
          })

          use sizes <- result.try(segment_sizes(
            options.sizes,
            report.environment,
            report.state,
            path,
            Context(None, None, Ordinary, dict.new(), None, False),
          ))
          let value_type = case subject.type_ {
            monotype.ErrorType -> monotype.ErrorType
            _ -> options.value_type
          }
          use bound <- result.try(bind_pattern(
            segment.value,
            value_type,
            report.environment,
            sizes.state,
            path,
          ))
          Ok(
            PatternReport(
              ..bound,
              diagnostics: list.flatten([
                report.diagnostics,
                options.diagnostics,
                sizes.diagnostics,
                bound.diagnostics,
              ]),
            ),
          )
        },
      )
    }
  }
}

/// Check one literal against the matched primitive type without treating it as a
/// new binding.
///
/// ```text
/// True pattern expects Bool; an integer pattern expects Int
/// ```
fn literal_pattern(
  pattern: ast.Pattern,
  subject: Type,
  expected: Type,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(PatternReport, Unsupported) {
  let span = ast.pattern_span(pattern)
  let checked =
    require(
      inferred(subject, state),
      expected,
      span,
      span,
      path,
      "A literal pattern must have the subject's type.",
    )
  Ok(PatternReport(environment, checked.state, checked.diagnostics, None))
}

/// Check corresponding product elements while threading pattern bindings and
/// constraints.
///
/// ```text
/// #(name, count) against #(String, Int) -> two local bindings
/// ```
fn bind_elements(
  patterns: List(ast.Pattern),
  types: List(Type),
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(PatternReport, Unsupported) {
  list.zip(patterns, types)
  |> list.try_fold(
    PatternReport(environment, state, [], None),
    fn(report, pair) {
      use bound <- result.try(bind_pattern(
        pair.0,
        pair.1,
        report.environment,
        report.state,
        path,
      ))
      Ok(
        PatternReport(
          ..bound,
          matched: None,
          diagnostics: list.append(report.diagnostics, bound.diagnostics),
        ),
      )
    },
  )
}

/// Include captured values and active control-flow types when deciding which
/// variables may be generalized.
///
/// ```text
/// a loop result or callable return variable can prevent premature generalization
/// ```
fn generalization_environment(
  environment: Environment,
  context: Context,
) -> List(Scheme) {
  let values = environment_schemes(environment)
  let returns = case context.returns {
    Some(value) -> [scheme.monomorphic(value)]
    None -> []
  }
  let loops = case context.loop {
    Some(value) -> [scheme.monomorphic(value)]
    None -> []
  }
  list.flatten([values, returns, loops])
}

/// Infer a binding, check any annotation and pattern, then generalize only
/// variables not captured by the surrounding context.
///
/// ```text
/// let identity = fn(x) { x } can generalize; captured monomorphic state cannot
/// ```
fn binding_statement(
  pattern: ast.Pattern,
  annotation: Option(ast.TypeAnnotation),
  value: ast.Expression,
  message: Option(ast.Expression),
  environment: Environment,
  previous: Inferred,
  path: String,
  context: Context,
) -> Result(#(Inferred, Environment), Unsupported) {
  let generics = context.generics
  use expected <- result.try(case annotation {
    None -> Ok(None)
    Some(annotation) ->
      annotation_type(annotation, generics, previous.state, path)
      |> result.map(Some)
  })
  use found <- result.try(expression_expected(
    value,
    expected,
    environment,
    previous.state,
    path,
    context,
  ))
  use found <- result.try(case annotation {
    None -> Ok(found)
    Some(annotation) ->
      annotation_type(annotation, generics, found.state, path)
      |> result.map(fn(type_) {
        let checked =
          require(
            found,
            type_,
            ast.type_span(annotation),
            ast.expression_span(value),
            path,
            "The binding must match its type annotation.",
          )
        // The annotation is the view the binding promises to its callers.
        // Checking that A fits Base must not leave the binding typed as A:
        //
        // ```pooka
        // let value: Base = A()
        // apply(value, fn(_) { B() }) // the callback may return another Base
        // ```
        // A rejected or already-broken initializer keeps its recovery type.
        case checked.type_ {
          monotype.ErrorType -> checked
          _ -> Inferred(..checked, type_: unify.apply(type_, checked.state))
        }
      })
  })

  use message <- result.try(check_message(
    message,
    environment,
    found.state,
    path,
    context,
    ast.pattern_span(pattern),
  ))
  use bound <- result.try(bind_pattern(
    pattern,
    found.type_,
    environment,
    message.state,
    path,
  ))
  let environment_variables =
    generalization_environment(environment, context)
    |> list.fold(set.new(), fn(found, value) {
      set.union(found, scheme.free_variables(value, bound.state))
    })
  let generalized_variables =
    set.difference(
      monotype.variables(unify.apply(found.type_, bound.state)),
      environment_variables,
    )
  let #(state, primitive_errors) =
    unify.settle_primitives(bound.state, generalized_variables)
  let bound =
    PatternReport(
      ..bound,
      state:,
      diagnostics: list.append(bound.diagnostics, primitive_errors),
    )
  // An evaluated call may allocate a mailbox, reference or other stateful
  // capability. Quantifying its fresh variables would let one runtime cell
  // acquire a different protocol at each use. Syntactic values can still be
  // polymorphic: lambdas allocate their effects anew when invoked.
  let generalization_context = case non_expansive(value) {
    True -> generalization_environment(environment, context)
    False -> [
      scheme.monomorphic(unify.apply(found.type_, bound.state)),
      ..generalization_environment(environment, context)
    ]
  }
  let locals =
    list.fold(
      ast.pattern_bindings(pattern),
      bound.environment,
      fn(locals, name) {
        case dict.get(locals, name.name) {
          Error(Nil) -> locals
          Ok(ModuleBinding(..))
          | Ok(NamespaceBinding(..))
          | Ok(ClassBinding(_))
          | Ok(EnumBinding(_))
          | Ok(InterfaceBinding(_)) -> locals
          Ok(Binding(value, _)) -> {
            let #(type_, _) = scheme.instantiate(value, bound.state)
            let generalized = case diagnostic.has_errors(primitive_errors) {
              True -> scheme.monomorphic(monotype.ErrorType)
              False ->
                scheme.generalize(type_, generalization_context, bound.state)
            }
            dict.insert(locals, name.name, Binding(generalized, name.span))
          }
        }
      },
    )
  Ok(#(
    Inferred(
      monotype.NilType,
      bound.state,
      list.flatten([
        previous.diagnostics,
        found.diagnostics,
        message.diagnostics,
        bound.diagnostics,
      ]),
    ),
    locals,
  ))
}

fn check_message(
  message: Option(ast.Expression),
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
  span: Span,
) -> Result(Inferred, Unsupported) {
  case message {
    None -> Ok(inferred(monotype.NilType, state))
    Some(message) ->
      expression_type(message, environment, state, path, context)
      |> result.map(require(
        _,
        monotype.StringType,
        span,
        ast.expression_span(message),
        path,
        "A diagnostic message must evaluate to String.",
      ))
  }
}

fn invalid_context(
  report: Inferred,
  span: Span,
  path: String,
  reason: String,
) -> Inferred {
  Inferred(
    monotype.ErrorType,
    report.state,
    list.append(report.diagnostics, [
      diagnostic.error("type.invalid_context", "invalid expression context")
      |> diagnostic.primary(
        location.new(path, span),
        "this expression cannot exit the current scope",
      )
      |> diagnostic.conclusion(reason),
    ]),
  )
}

/// Check a callable under its own return boundary without supplying extra
/// contextual parameter types.
///
/// ```text
/// named function -> fresh local parameter and return context
/// ```
fn callable(
  parameters: List(ast.Parameter),
  annotation: Option(ast.TypeAnnotation),
  body: ast.Block,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  outer: Context,
) -> Result(Inferred, Unsupported) {
  callable_expected(
    parameters,
    annotation,
    body,
    span,
    environment,
    state,
    path,
    outer,
    None,
  )
}

/// Seed unannotated callback parameters from an expected function type before
/// checking the body. Explicit universal annotations remain rigid and captures
/// are checked for escapes.
///
/// ```text
/// expected fn(User) -> b gives unannotated callback user the User type
/// ```
fn callable_expected(
  parameters: List(ast.Parameter),
  annotation: Option(ast.TypeAnnotation),
  body: ast.Block,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  outer: Context,
  expected: Option(Type),
) -> Result(Inferred, Unsupported) {
  let original = state
  let variables =
    list.flat_map(parameters, fn(parameter) {
      case parameter.annotation {
        Some(value) -> annotation_variables(value)
        None -> []
      }
    })
  let variables =
    list.append(variables, case annotation {
      Some(value) -> annotation_variables(value)
      None -> []
    })
    |> list.unique
  let #(generics, introduced, state) =
    list.fold(variables, #(outer.generics, [], state), fn(acc, name) {
      let #(generics, introduced, state) = acc
      case dict.has_key(generics, name) {
        True -> acc
        False -> {
          let #(id, rigid, state) = unify.fresh_rigid(name, state)
          #(dict.insert(generics, name, rigid), [id, ..introduced], state)
        }
      }
    })
  use #(parameter_types, locals, state) <- result.try(parameters_type(
    parameters,
    environment,
    state,
    generics,
    path,
  ))
  let state = case expected {
    Some(expected) ->
      case unify.apply(expected, state) {
        monotype.FunctionType(expected_parameters, _) ->
          list.zip(parameters, list.zip(parameter_types, expected_parameters))
          |> list.fold(state, fn(state, pair) {
            case pair.0.annotation {
              Some(_) -> state
              None ->
                case
                  unify.unify(
                    pair.1.0,
                    pair.1.1,
                    unify.Origin(
                      location.new(path, span),
                      location.new(path, span),
                      "A callback receives its parameter type from the call.",
                    ),
                    state,
                  )
                {
                  Ok(state) -> state
                  Error(_) -> state
                }
            }
          })
        _ -> state
      }
    None -> state
  }
  use #(return_type, state) <- result.try(case annotation {
    None ->
      case expected {
        Some(type_) ->
          case unify.apply(type_, state) {
            monotype.FunctionType(_, result) ->
              case has_interface_view(result) {
                True -> Ok(#(result, state))
                False -> Ok(unify.fresh(state))
              }
            _ -> Ok(unify.fresh(state))
          }
        None -> Ok(unify.fresh(state))
      }
    Some(value) ->
      annotation_type(value, generics, state, path)
      |> result.map(fn(value) { #(value, state) })
  })
  use report <- result.try(block_expected(
    body,
    locals,
    state,
    path,
    Context(
      Some(return_type),
      None,
      Ordinary,
      generics,
      None,
      outer.actor_writes,
    ),
    Some(return_type),
  ))
  let expected_span = case annotation {
    Some(value) -> ast.type_span(value)
    None -> body.span
  }
  let found_span = case list.last(body.statements) {
    Ok(value) -> ast.statement_span(value)
    Error(Nil) -> body.span
  }
  let checked =
    require(
      report,
      return_type,
      expected_span,
      found_span,
      path,
      "The final expression must match the callable's result type.",
    )
  let #(state, primitive_errors) =
    unify.settle_primitives(checked.state, set.new())
  let checked =
    Inferred(
      state:,
      type_: case diagnostic.has_errors(primitive_errors) {
        True -> monotype.ErrorType
        False -> checked.type_
      },
      diagnostics: list.append(checked.diagnostics, primitive_errors),
    )
  // With no new rigid IDs, there is nothing that can escape this callable.
  let escaped = case introduced {
    [] -> False
    [_, ..] -> {
      let introduced = set.from_list(introduced)
      environment
      |> generalization_environment(outer)
      |> list.any(fn(binding) {
        let rigid = scheme.rigid_variables(binding, checked.state)
        !set.is_empty(set.intersection(rigid, introduced))
      })
    }
  }
  case escaped {
    True ->
      Ok(Inferred(
        monotype.ErrorType,
        original,
        list.append(checked.diagnostics, [
          diagnostic.error(
            "type.generic_escape",
            "generic annotation escapes its callable",
          )
          |> diagnostic.primary(
            location.new(path, span),
            "a universal type variable constrains a captured binding",
          )
          |> diagnostic.conclusion(
            "A captured monomorphic value cannot depend on a type variable that is universal only inside this callable.",
          ),
        ]),
      ))
    False -> {
      let result_type = case checked.type_ {
        monotype.ErrorType -> monotype.ErrorType
        _ -> return_type
      }
      let raw =
        unify.apply(
          monotype.FunctionType(parameter_types, result_type),
          checked.state,
        )
      case introduced {
        [] -> Ok(Inferred(raw, checked.state, checked.diagnostics))
        [_, ..] -> {
          let #(replacements, state) =
            list.fold(
              list.reverse(introduced),
              #(dict.new(), checked.state),
              fn(acc, id) {
                let #(replacements, state) = acc
                let #(variable, state) = unify.fresh(state)
                #(dict.insert(replacements, id, variable), state)
              },
            )
          Ok(Inferred(
            monotype.replace_rigids(raw, replacements),
            state,
            checked.diagnostics,
          ))
        }
      }
    }
  }
}

/// Publish an independently quantified contract only when all parameters and the
/// result are annotated. Recursive callers can instantiate that promise before
/// the body is checked.
///
/// ```text
/// make(value: a) -> Box(a) is available polymorphically inside a recursive nominal group
/// ```
pub fn declared_scheme(
  function: ast.Function,
  state: unify.State,
  path: String,
) -> Option(#(Scheme, unify.State)) {
  case
    option.is_some(function.return_type)
    && list.all(function.parameters, fn(parameter) {
      option.is_some(parameter.annotation)
    })
  {
    True -> recovery_scheme(function, state, path)
    False -> None
  }
}

/// Recover only the contract written by the author. A failed implementation is
/// still an error, but its declared result can keep later callers well typed.
/// Missing annotations become error types rather than guesses.
///
/// ```pooka
/// make() -> List(Box) { [Box("wrong")] }
/// // The body fails. A caller still knows that each returned element is Box.
/// ```
pub fn recovery_scheme(
  function: ast.Function,
  state: unify.State,
  path: String,
) -> Option(#(Scheme, unify.State)) {
  let annotations =
    list.map(function.parameters, fn(parameter) { parameter.annotation })
  case option.values([function.return_type, ..annotations]) {
    [] -> None
    [_, ..] -> {
      let written = option.values([function.return_type, ..annotations])
      let #(generics, variables, state) =
        written
        |> list.flat_map(annotation_variables)
        |> list.unique
        |> list.fold(#(dict.new(), [], state), fn(acc, name) {
          let #(generics, variables, state) = acc
          let #(variable, state) = unify.fresh(state)
          let id = case variable {
            monotype.Variable(id) -> [id]
            _ -> []
          }
          #(
            dict.insert(generics, name, variable),
            list.append(variables, id),
            state,
          )
        })
      let declared =
        annotations
        |> list.try_map(fn(annotation) {
          case annotation {
            Some(value) -> annotation_type(value, generics, state, path)
            None -> Ok(monotype.ErrorType)
          }
        })
        |> result.try(fn(parameters) {
          let result = case function.return_type {
            Some(value) -> annotation_type(value, generics, state, path)
            None -> Ok(monotype.ErrorType)
          }
          result |> result.map(monotype.FunctionType(parameters, _))
        })
      case declared {
        Ok(type_) -> Some(#(scheme.quantified(type_, variables), state))
        Error(_) -> None
      }
    }
  }
}

fn annotation_variables(annotation: ast.TypeAnnotation) -> List(String) {
  case annotation {
    ast.TypeVariable(name, _) -> [name]
    ast.NamedType(arguments:, ..) | ast.TupleType(elements: arguments, ..) ->
      list.flat_map(arguments, annotation_variables)
    ast.FunctionType(parameters, result, _) ->
      list.flat_map([result, ..parameters], annotation_variables)
  }
}

/// Check the inferred named-function signature against its declared universal
/// contract.
///
/// ```text
/// declared fn(a) -> a must work for every a, not only Int
/// ```
pub fn validate_signature(
  function: ast.Function,
  actual: Type,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  validate_signature_in(function, actual, state, path, dict.new())
}

/// Validate a method's contract with the owning class's generic parameters in
/// scope.
///
/// ```text
/// Box(a).map(fn(a) -> b) -> Box(b) keeps class a and method b distinct
/// ```
pub fn validate_method_signature(
  class: nominal.Class,
  function: ast.Function,
  actual: Type,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  validate_signature_in(function, actual, state, path, class_generics(class))
}

/// Validate a callable signature using the supplied generic context rather than
/// specializing universal variables.
///
/// ```text
/// a concrete implementation cannot quietly narrow a universal parameter
/// ```
fn validate_signature_in(
  function: ast.Function,
  actual: Type,
  state: unify.State,
  path: String,
  outer_generics: Dict(String, Type),
) -> Result(Inferred, Unsupported) {
  let variables =
    list.flat_map(function.parameters, fn(parameter) {
      case parameter.annotation {
        Some(value) -> annotation_variables(value)
        None -> []
      }
    })
  let variables =
    list.append(variables, case function.return_type {
      Some(value) -> annotation_variables(value)
      None -> []
    })
    |> list.unique
  let #(generics, state) =
    list.fold(variables, #(outer_generics, state), fn(acc, name) {
      let #(generics, state) = acc
      case dict.has_key(generics, name) {
        True -> #(generics, state)
        False -> {
          let #(_, variable, state) = unify.fresh_rigid(name, state)
          #(dict.insert(generics, name, variable), state)
        }
      }
    })
  use #(parameters, _, state) <- result.try(parameters_type(
    function.parameters,
    dict.new(),
    state,
    generics,
    path,
  ))
  use #(return_type, state) <- result.try(case function.return_type {
    Some(value) ->
      annotation_type(value, generics, state, path)
      |> result.map(fn(value) { #(value, state) })
    None -> Ok(unify.fresh(state))
  })
  let checked =
    require(
      inferred(unify.apply(actual, state), state),
      monotype.FunctionType(parameters, return_type),
      function.name.span,
      function.span,
      path,
      "Recursive inference must preserve the function's written universal signature.",
    )
  Ok(Inferred(actual, state, checked.diagnostics))
}

/// Read a foreign function's declared signature without inventing a Pooka
/// implementation body.
///
/// ```text
/// external abs(value: Int) -> Int -> checked callable contract
/// ```
pub fn infer_external_function(
  function: ast.ExternalFunction,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  let annotation = function.return_type
  use annotations <- result.try(
    list.try_map(function.parameters, fn(parameter) {
      case parameter.annotation {
        Some(value) -> Ok(value)
        None ->
          Error(Unsupported(
            parameter.span,
            "external parameter annotation required",
          ))
      }
    }),
  )
  let variables =
    list.flat_map([annotation, ..annotations], annotation_variables)
    |> list.unique
  let #(generics, state) =
    list.fold(variables, #(dict.new(), state), fn(acc, name) {
      let #(generics, state) = acc
      let #(variable, state) = unify.fresh(state)
      #(dict.insert(generics, name, variable), state)
    })
  use parameters <- result.try(
    list.try_map(annotations, annotation_type(_, generics, state, path)),
  )
  use returned <- result.try(annotation_type(annotation, generics, state, path))
  Ok(inferred(monotype.FunctionType(parameters, returned), state))
}

/// Check a test body with its own callable context. A skipped test is still
/// source that must type-check.
///
/// ```text
/// test body -> inferred report, even when the runner will skip execution
/// ```
pub fn infer_test(
  source_test: ast.Test,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  let #(core, state) = core_environment(state)
  block_type(
    source_test.body,
    dict.merge(core, environment),
    state,
    path,
    Context(None, None, Ordinary, dict.new(), None, False),
  )
}

/// Extract ordinary value schemes from the environment for free-variable and
/// escape analysis.
///
/// ```text
/// captured value schemes -> variables unavailable for generalization
/// ```
pub fn environment_schemes(environment: Environment) -> List(Scheme) {
  dict.values(environment)
  |> list.flat_map(fn(value) {
    case value {
      Binding(value, _) -> [value]
      ModuleBinding(_, values, namespaces) ->
        list.append(
          dict.values(values),
          list.flat_map(dict.values(namespaces), dict.values),
        )
      NamespaceBinding(_, functions) -> dict.values(functions)
      ClassBinding(_) | InterfaceBinding(_) | EnumBinding(_) -> []
    }
  })
}

fn module_member(
  identity: String,
  declarations: Dict(String, Scheme),
  name: ast.Name,
  state: unify.State,
  path: String,
) -> Inferred {
  case dict.get(declarations, name.name) {
    Ok(value) -> {
      let #(type_, state) = scheme.instantiate(value, state)
      inferred(type_, state)
    }
    Error(Nil) ->
      Inferred(monotype.ErrorType, state, [
        diagnostic.error(
          "type.unknown_module_member",
          "unknown module declaration",
        )
        |> diagnostic.primary(
          location.new(path, name.span),
          "`"
            <> identity
            <> "` has no inferred public declaration named `"
            <> name.name
            <> "`",
        )
        |> diagnostic.conclusion(
          "Use a public declaration from the imported module.",
        ),
      ])
  }
}

fn segment_sizes(
  values: List(ast.BitArrayOption),
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  list.try_fold(values, inferred(monotype.NilType, state), fn(report, option) {
    let value = case option {
      ast.SizeOption(value, _) | ast.UnitOption(value, _) -> value
      ast.NamedOption(_, _) ->
        panic as "only size and unit options are collected"
    }
    use found <- result.try(expression_type(
      value,
      environment,
      report.state,
      path,
      context,
    ))
    let checked =
      require(
        found,
        monotype.IntType,
        ast.expression_span(value),
        ast.expression_span(value),
        path,
        "Bit-array size and unit expressions must have type Int.",
      )
    Ok(Inferred(
      monotype.NilType,
      checked.state,
      list.flatten([
        report.diagnostics,
        checked.diagnostics,
        case option, diagnostic.has_errors(checked.diagnostics) {
          ast.UnitOption(_, span), False ->
            bit_array.constant_unit(value, span, path)
          _, _ -> []
        },
      ]),
    ))
  })
}

fn external_member(
  namespace: String,
  functions: Dict(String, Scheme),
  name: ast.Name,
  state: unify.State,
  path: String,
) -> Inferred {
  case dict.get(functions, name.name) {
    Ok(value) -> {
      let #(type_, state) = scheme.instantiate(value, state)
      inferred(type_, state)
    }
    Error(Nil) ->
      Inferred(monotype.ErrorType, state, [
        diagnostic.error(
          "type.unknown_external_function",
          "unknown namespace function",
        )
        |> diagnostic.primary(
          location.new(path, name.span),
          "`" <> namespace <> "` declares no function `" <> name.name <> "`",
        )
        |> diagnostic.conclusion("Call a function declared by the namespace."),
      ])
  }
}

fn namespace_as_value(name: String, span: Span, path: String) -> Diagnostic {
  diagnostic.error("type.external_namespace_value", "namespace used as a value")
  |> diagnostic.primary(
    location.new(path, span),
    "`" <> name <> "` is a namespace, not a value",
  )
  |> diagnostic.conclusion(
    "Only the functions of an external or native namespace can be used, as `"
    <> name
    <> ".function(...)`.",
  )
}

fn field_access(
  subject: ast.Expression,
  name: ast.Name,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  let module = case subject {
    ast.Variable(alias, _) -> dict.get(environment, alias)
    ast.TypeName(namespace, _) -> dict.get(environment, namespace)

    ast.FieldAccess(ast.Variable(alias, _), namespace, _) ->
      case dict.get(environment, alias) {
        Ok(ModuleBinding(_, _, namespaces)) ->
          dict.get(namespaces, namespace.name)
          |> result.map(NamespaceBinding(namespace.name, _))
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
  case module {
    Ok(NamespaceBinding(namespace, functions)) ->
      Ok(external_member(namespace, functions, name, state, path))

    Ok(ModuleBinding(identity, declarations, namespaces)) ->
      case dict.has_key(namespaces, name.name) {
        True ->
          Ok(
            Inferred(monotype.ErrorType, state, [
              namespace_as_value(name.name, span, path),
            ]),
          )
        False -> Ok(module_member(identity, declarations, name, state, path))
      }
    _ -> {
      let receiver_span = ast.expression_span(subject)
      use subject <- result.try(expression_type(
        subject,
        environment,
        state,
        path,
        context,
      ))
      case subject.type_ {
        monotype.ErrorType -> Ok(subject)
        _ -> Ok(object_member(subject, receiver_span, name, path))
      }
    }
  }
}

fn named_annotation(
  qualifier: String,
  name: String,
  arguments: List(Type),
  span: Span,
  state: unify.State,
  path: String,
) -> Result(Type, Unsupported) {
  let descriptor = case unify.named_class(state, path, qualifier, name) {
    Ok(class) ->
      Ok(#(
        class.module,
        class.source.name.name,
        nominal.kind(class),
        list.length(class.parameters),
      ))
    Error(Nil) ->
      unify.named_interface(state, path, qualifier, name)
      |> result.map(fn(interface) {
        #(
          interface.module,
          interface.source.name.name,
          monotype.InterfaceKind,
          list.length(interface.parameters),
        )
      })
      |> result.lazy_or(fn() {
        unify.named_enum(state, path, qualifier, name)
        |> result.map(fn(enum) {
          #(enum.module, enum.source.name.name, monotype.EnumKind, 0)
        })
      })
  }
  use descriptor <- result.try(
    descriptor
    |> result.map_error(fn(_) { Unsupported(span, "unknown nominal type") }),
  )
  case list.length(arguments) == descriptor.3 {
    True ->
      Ok(monotype.Nominal(descriptor.0, descriptor.1, descriptor.2, arguments))
    False -> Error(Unsupported(span, "nominal type argument arity"))
  }
}

/// Resolve a prepared class constructor and instantiate its generic arguments for
/// this use.
///
/// ```text
/// Box(1) and Box("oak") may instantiate different class arguments
/// ```
fn class_constructor(
  identity: nominal.Identity,
  span: Span,
  state: unify.State,
  path: String,
) -> Inferred {
  case unify.class(state, identity) {
    Error(Nil) -> inferred(monotype.ErrorType, state)
    Ok(class) -> {
      use <- bool.lazy_guard(!unify.constructible(state, class), fn() {
        Inferred(monotype.ErrorType, state, [abstract_class(class, span, path)])
      })
      let #(arguments, state) =
        fresh_types(list.length(class.parameters), state)
      let type_ =
        nominal.instantiate(
          unify.apply(class.constructor, state),
          class,
          arguments,
        )
      let #(replacements, state) =
        list.fold(
          class.constructor_quantified,
          #(dict.new(), state),
          fn(acc, id) {
            let #(fresh, state) = unify.fresh(acc.1)
            #(dict.insert(acc.0, id, fresh), state)
          },
        )
      let report = inferred(monotype.replace(type_, replacements), state)
      case class.ready {
        True -> report
        False ->
          Inferred(..report, type_: monotype.ErrorType, diagnostics: [
            diagnostic.error(
              "type.recursive_constructor",
              "constructor signature is not available yet",
            )
            |> diagnostic.primary(
              location.new(path, span),
              "a constructor cannot use itself before its fields have been checked",
            ),
          ])
      }
    }
  }
}

fn fresh_types(count: Int, state: unify.State) -> #(List(Type), unify.State) {
  let #(values, state) =
    list.fold(list.repeat(Nil, count), #([], state), fn(acc, _) {
      let #(value, state) = unify.fresh(acc.1)
      #([value, ..acc.0], state)
    })
  #(list.reverse(values), state)
}

/// Check a field or method against the nominal receiver's substituted metadata
/// and visibility rules.
///
/// ```text
/// Box(Int).value -> Int; a private field needs the correct owner
/// ```
fn object_member(
  subject: Inferred,
  receiver_span: Span,
  name: ast.Name,
  path: String,
) -> Inferred {
  let state = subject.state
  case unify.apply(subject.type_, state) {
    monotype.Nominal(module, class_name, kind, arguments)
      if kind == monotype.ClassKind || kind == monotype.ActorKind
    ->
      case unify.class(state, #(module, class_name)) {
        Error(Nil) -> subject
        Ok(class) -> {
          use <- bool.lazy_guard(
            class.actor
              && list.any(class.fields, fn(field) {
              field.name.name == name.name
            }),
            fn() {
              member_error(
                subject,
                name,
                path,
                "actor_field_access",
                "actor state is isolated",
                "Actor fields are accessible only implicitly inside their owning actor.",
              )
            },
          )

          let member = case
            list.find(class.fields, fn(field) { field.name.name == name.name })
          {
            Ok(field) -> Ok(#(field.type_, [], field.owner, field.name.span))
            Error(Nil) ->
              list.find(class.methods, fn(method) {
                method.name.name == name.name
              })
              |> result.map(fn(method) {
                #(
                  method.type_,
                  method.quantified,
                  method.owner,
                  method.name.span,
                )
              })
          }

          let declaring = case member {
            Ok(#(_, _, owner, _)) -> owner
            Error(Nil) -> nominal.identity(class)
          }
          case
            string.starts_with(name.name, "_")
            && unify.owner(state) != Some(declaring),
            member
          {
            True, _ ->
              member_error(
                subject,
                name,
                path,
                "private_member",
                case class.actor {
                  True -> "private actor member"
                  False -> "private class member"
                },
                "This member is accessible only inside its declaring class.",
              )
            False, Error(Nil) ->
              member_error(
                subject,
                name,
                path,
                "unknown_member",
                case class.actor {
                  True -> "unknown actor message"
                  False -> "unknown class member"
                },
                case class.actor {
                  True ->
                    "The actor declares no ordinary method or behavior with this name."
                  False ->
                    "The class declares no field or method with this name."
                },
              )
            False, Ok(#(type_, quantified, owner, target)) -> {
              let state = case unify.class(state, owner) {
                Ok(declaring) ->
                  unify.remember_member(
                    state,
                    name.span,
                    location.new(declaring.path, target),
                  )
                Error(_) -> state
              }
              let type_ =
                nominal.instantiate(unify.apply(type_, state), class, arguments)
              let #(mapping, state) =
                list.fold(quantified, #(dict.new(), state), fn(acc, id) {
                  let #(variable, state) = unify.fresh(acc.1)
                  #(dict.insert(acc.0, id, variable), state)
                })
              Inferred(
                monotype.replace(type_, mapping),
                state,
                subject.diagnostics,
              )
            }
          }
        }
      }
    monotype.Nominal(module, interface_name, monotype.InterfaceKind, arguments) -> {
      case unify.interface(state, #(module, interface_name)) {
        Error(Nil) -> subject
        Ok(interface) ->
          case
            list.find(interface.methods, fn(method) {
              method.name.name == name.name
            })
          {
            Error(Nil) ->
              member_error(
                subject,
                name,
                path,
                "unknown_member",
                "unknown interface member",
                "The interface declares no method with this name.",
              )
            Ok(method) -> {
              let type_ =
                nominal.instantiate_interface(
                  method.type_,
                  interface,
                  arguments,
                )
              let #(type_, state) =
                scheme.instantiate(
                  scheme.quantified(type_, method.quantified),
                  state,
                )
              let state =
                unify.remember_member(
                  state,
                  name.span,
                  location.new(interface.path, method.name.span),
                )
              Inferred(type_, state, subject.diagnostics)
            }
          }
      }
    }
    type_ ->
      Inferred(
        ..subject,
        type_: monotype.ErrorType,
        diagnostics: list.append(subject.diagnostics, [
          diagnostic.error(
            "type.invalid_member_subject",
            "receiver has no members",
          )
          |> diagnostic.primary(
            location.new(path, receiver_span),
            "This receiver has type `" <> monotype.to_string(type_) <> "`.",
          ),
        ]),
      )
  }
}

fn member_error(
  report: Inferred,
  name: ast.Name,
  path: String,
  id: String,
  title: String,
  detail: String,
) -> Inferred {
  Inferred(
    ..report,
    type_: monotype.ErrorType,
    diagnostics: list.append(report.diagnostics, [
      diagnostic.error("type." <> id, title)
      |> diagnostic.primary(location.new(path, name.span), detail),
    ]),
  )
}

/// Check initialization against the owning field's type while preserving
/// constructor-specific access rules.
///
/// ```text
/// self.value = expression -> expression must match declared field type
/// ```
fn constructor_assignment(
  target: ast.AssignmentTarget,
  value: ast.Expression,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  case context.constructing, target {
    Some(identity), ast.AssignField(ast.SelfExpression(_), name, _) -> {
      use class <- result.try(
        unify.class(state, identity)
        |> result.map_error(fn(_) { Unsupported(span, "constructor receiver") }),
      )
      use field <- result.try(
        list.find(class.fields, fn(field) { field.name.name == name.name })
        |> result.map_error(fn(_) {
          Unsupported(span, "constructor field target")
        }),
      )
      let value_span = ast.expression_span(value)
      use value <- result.try(expression_type(
        value,
        environment,
        state,
        path,
        context,
      ))
      let checked =
        require(
          value,
          field.type_,
          field.name.span,
          value_span,
          path,
          "Field initialization must agree with the class field type.",
        )
      Ok(Inferred(..checked, type_: monotype.NilType))
    }
    _, _ -> Error(Unsupported(span, "assignment outside class construction"))
  }
}

/// Introduce the receiver's fields and callable members into the method's lexical
/// environment.
///
/// ```text
/// an implicit value reference can resolve to self.value inside its class
/// ```
fn class_environment(
  class: nominal.Class,
  environment: Environment,
  state: unify.State,
) -> Environment {
  let visible = fn(name: String, owner: nominal.Identity) {
    !string.starts_with(name, "_") || owner == nominal.identity(class)
  }
  let environment =
    class.fields
    |> list.filter(fn(field) { visible(field.name.name, field.owner) })
    |> list.fold(environment, fn(environment, field) {
      dict.insert(
        environment,
        field.name.name,
        Binding(scheme.monomorphic(field.type_), field.name.span),
      )
    })
  class.methods
  |> list.filter(fn(method) { visible(method.name.name, method.owner) })
  |> list.fold(environment, fn(environment, method) {
    dict.insert(
      environment,
      method.name.name,
      Binding(
        scheme.quantified(unify.apply(method.type_, state), method.quantified),
        method.name.span,
      ),
    )
  })
}

fn class_generics(class: nominal.Class) -> Dict(String, Type) {
  list.zip(class.source.type_parameters, class.parameters)
  |> list.map(fn(pair) { #(pair.0.name, pair.1.1) })
  |> dict.from_list
}

/// Infer construction with an owning class and a construction context, then
/// restore the previous owner.
///
/// ```text
/// constructor field assignment is allowed; ordinary module assignment is not
/// ```
pub fn infer_constructor(
  class: nominal.Class,
  constructor: ast.Constructor,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  let previous_owner = unify.owner(state)
  let state = unify.with_owner(state, Some(nominal.identity(class)))
  let #(core, state) = core_environment(state)
  let environment =
    class_environment(class, dict.merge(core, environment), state)
  let generics = class_generics(class)
  use #(parameters, locals, state) <- result.try(parameters_type(
    constructor.parameters,
    environment,
    state,
    generics,
    path,
  ))
  use report <- result.try(block_type(
    constructor.body,
    locals,
    state,
    path,
    Context(
      None,
      None,
      Ordinary,
      generics,
      Some(nominal.identity(class)),
      False,
    ),
  ))
  Ok(Inferred(
    monotype.FunctionType(parameters, nominal.type_(class)),
    unify.with_owner(report.state, previous_owner),
    report.diagnostics,
  ))
}

/// Infer a method with class generics and private ownership in scope.
///
/// ```text
/// Box(a).get() -> a uses the owning class's a
/// ```
pub fn infer_method(
  class: nominal.Class,
  method: ast.Function,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  let previous_owner = unify.owner(state)
  let state = unify.with_owner(state, Some(nominal.identity(class)))
  let #(core, state) = core_environment(state)
  use report <- result.try(callable(
    method.parameters,
    method.return_type,
    method.body,
    method.span,
    class_environment(class, dict.merge(core, environment), state),
    state,
    path,
    Context(None, None, Ordinary, class_generics(class), None, class.actor),
  ))
  Ok(Inferred(..report, state: unify.with_owner(report.state, previous_owner)))
}

/// Check an optional field initializer under its class environment.
///
/// ```text
/// let count: Int = 0 -> default matches Int
/// ```
pub fn infer_field_default(
  class: nominal.Class,
  field: ast.Field,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(Inferred, Unsupported) {
  case field.value {
    None -> Ok(inferred(monotype.NilType, state))
    Some(value) -> {
      let #(core, state) = core_environment(state)
      use expected <- result.try(case field.annotation {
        Some(annotation) ->
          annotation_type(annotation, class_generics(class), state, path)
          |> result.map(Some)
        None -> Ok(None)
      })
      expression_expected(
        value,
        expected,
        dict.merge(core, environment),
        state,
        path,
        Context(None, None, Ordinary, class_generics(class), None, False),
      )
    }
  }
}

/// Check each argument against the known parameter signature and return the
/// substituted result type.
///
/// ```text
/// fn(Int) -> String called with Bool -> argument diagnostic
/// ```
fn known_function_call(
  callee: Inferred,
  callee_span: Span,
  arguments: List(ast.Expression),
  argument_types: List(Type),
  report: Inferred,
  path: String,
  otherwise: fn() -> Result(Inferred, Unsupported),
) -> Result(Inferred, Unsupported) {
  // Resolve the callable itself, keeping its parameter variables attached to
  // the argument origins that constrained them earlier in this call.
  case unify.dereference(callee.type_, report.state).0 {
    monotype.FunctionType(parameters, result) ->
      case list.length(parameters) == list.length(arguments) {
        False -> otherwise()
        True -> {
          let initial =
            Inferred(
              result,
              report.state,
              list.append(callee.diagnostics, report.diagnostics),
            )
          let checked =
            list.zip(parameters, list.zip(arguments, argument_types))
            |> list.fold(initial, fn(report, pair) {
              let #(parameter, #(argument, found)) = pair
              let checked =
                require(
                  Inferred(found, report.state, []),
                  parameter,
                  callee_span,
                  ast.expression_span(argument),
                  path,
                  "Each argument must match the type of its parameter.",
                )
              Inferred(
                result,
                checked.state,
                list.append(report.diagnostics, checked.diagnostics),
              )
            })
          let type_ = case diagnostic.has_errors(checked.diagnostics) {
            True -> monotype.ErrorType
            False -> unify.apply(result, checked.state)
          }
          Ok(Inferred(..checked, type_:))
        }
      }
    monotype.Variable(_) | monotype.ErrorType -> otherwise()
    type_ ->
      Ok(Inferred(
        monotype.ErrorType,
        report.state,
        list.flatten([
          callee.diagnostics,
          report.diagnostics,
          [
            diagnostic.error("type.not_callable", "value is not callable")
            |> diagnostic.primary(
              location.new(path, callee_span),
              "This value has type `" <> monotype.to_string(type_) <> "`.",
            ),
          ],
        ]),
      ))
  }
}

fn super_member(
  name: ast.Name,
  span: Span,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  let current = case context.constructing {
    Some(identity) -> Some(identity)
    None -> unify.owner(state)
  }
  use class <- result.try(
    option.to_result(current, Nil)
    |> result.try(unify.class(state, _))
    |> result.map_error(fn(_) { Unsupported(span, "super outside a class") }),
  )
  use link <- result.try(option.to_result(
    class.superclass,
    Unsupported(span, "super without a superclass"),
  ))
  use parent <- result.try(
    unify.class(state, link.identity)
    |> result.map_error(fn(_) { Unsupported(span, "unregistered superclass") }),
  )
  let view = fn(type_) {
    nominal.instantiate(unify.apply(type_, state), parent, link.arguments)
  }
  let fresh_quantified = fn(type_, quantified, state) {
    let #(mapping, state) =
      list.fold(quantified, #(dict.new(), state), fn(acc, id) {
        let #(variable, state) = unify.fresh(acc.1)
        #(dict.insert(acc.0, id, variable), state)
      })
    #(monotype.replace(type_, mapping), state)
  }
  case name.name {
    "new" ->
      case view(parent.constructor) {
        monotype.FunctionType(parameters, _) -> {
          let #(type_, state) =
            fresh_quantified(
              monotype.FunctionType(parameters, monotype.NilType),
              parent.constructor_quantified,
              state,
            )
          Ok(inferred(type_, state))
        }
        _ -> Ok(inferred(monotype.ErrorType, state))
      }
    _ ->
      case
        list.find(parent.methods, fn(method) {
          method.name.name == name.name
          && !string.starts_with(method.name.name, "_")
        })
      {
        Ok(method) -> {
          let #(type_, state) =
            fresh_quantified(view(method.type_), method.quantified, state)
          Ok(inferred(type_, state))
        }
        Error(Nil) ->
          Ok(
            Inferred(monotype.ErrorType, state, [
              diagnostic.error(
                "type.unknown_super_member",
                "unknown superclass method",
              )
              |> diagnostic.primary(
                location.new(path, name.span),
                "`"
                  <> parent.source.name.name
                  <> "` has no method `"
                  <> name.name
                  <> "`",
              )
              |> diagnostic.conclusion(
                "`super` can call the public methods of the immediate superclass.",
              ),
            ]),
          )
      }
  }
}

fn abstract_class(
  class: nominal.Class,
  span: Span,
  path: String,
) -> Diagnostic {
  let name = class.source.name.name
  diagnostic.error(
    "type.abstract_class",
    "class cannot be constructed directly",
  )
  |> diagnostic.primary(
    location.new(path, span),
    "`" <> name <> "` has subclasses and no `new`",
  )
  |> diagnostic.conclusion(
    "Only the subclasses of `" <> name <> "` can be constructed.",
  )
  |> diagnostic.help(
    "Construct one of its subclasses, or declare `new` in `" <> name <> "`.",
  )
}

/// Constrain a shared result slot to the nearest compatible type known from its
/// alternatives.
///
/// ```text
/// Some(Tmp) and Some(Con) branches -> Option(Ref)
/// ```
fn join_into(
  target: Type,
  types: List(Type),
  span: Span,
  path: String,
  state: unify.State,
) -> unify.State {
  let known =
    types
    |> list.map(unify.apply(_, state))
    |> list.filter(fn(type_) {
      case type_ {
        monotype.Variable(_) -> False
        _ -> True
      }
    })
  case unify.join(state, known) {
    Ok(joined) -> {
      let origin =
        unify.Origin(
          location.new(path, span),
          location.new(path, span),
          "Values share their nearest compatible common type.",
        )
      case unify.unify(target, joined, origin, state) {
        Ok(state) -> state
        Error(_) -> state
      }
    }
    Error(Nil) -> state
  }
}

/// Check writes only in the actor contexts that permit mutation. The field's
/// declared type still constrains every new value.
///
/// ```text
/// actor var count: Int accepts count += 1, not a String assignment
/// ```
fn actor_assignment(
  name: ast.Name,
  operator: ast.AssignmentOperator,
  value: ast.Expression,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  let descriptor = case unify.owner(state) {
    Some(identity) -> unify.class(state, identity)
    None -> Error(Nil)
  }
  use class <- result.try(
    descriptor
    |> result.map_error(fn(_) {
      Unsupported(span, "state assignment outside an actor")
    }),
  )
  use field <- result.try(
    list.find(class.fields, fn(field) { field.name.name == name.name })
    |> result.map_error(fn(_) { Unsupported(span, "unknown actor state") }),
  )
  let mutable =
    list.any(class.source.members, fn(member) {
      case member {
        ast.FieldMember(source) ->
          source.name.name == name.name && source.mutability == ast.Mutable
        _ -> False
      }
    })
  let unshadowed = case dict.get(environment, name.name) {
    Ok(Binding(_, at)) -> at == field.name.span
    _ -> False
  }
  use <- bool.lazy_guard(
    !class.actor || !context.actor_writes || !mutable || !unshadowed,
    fn() {
      Ok(
        Inferred(monotype.ErrorType, state, [
          diagnostic.error(
            "type.actor_state_assignment",
            "actor state cannot be assigned here",
          )
          |> diagnostic.primary(
            location.new(path, span),
            "Only an unshadowed var field in an actor method or behavior may be updated; captured fields are immutable.",
          ),
        ]),
      )
    },
  )
  let value = case operator {
    ast.Assign -> value
    _ ->
      ast.Binary(
        case operator {
          ast.AddAssign -> ast.Add
          ast.SubtractAssign -> ast.Subtract
          ast.MultiplyAssign -> ast.Multiply
          ast.Assign -> ast.Add
        },
        ast.Variable(name.name, name.span),
        value,
        span,
      )
  }
  use found <- result.try(expression_type(
    value,
    environment,
    state,
    path,
    context,
  ))
  let checked =
    require(
      found,
      field.type_,
      field.name.span,
      ast.expression_span(value),
      path,
      "Actor state updates must preserve the declared field type.",
    )
  Ok(Inferred(..checked, type_: monotype.NilType))
}

/// Check list iteration or the explicit iterator interface and bind the loop
/// pattern to its element type.
///
/// ```text
/// loop Box(value) in boxes -> value gets the Box field type
/// ```
fn infer_iteration(
  iteration: ast.Iteration,
  body: ast.Block,
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
) -> Result(Inferred, Unsupported) {
  use source <- result.try(expression_type(
    iteration.iterable,
    environment,
    state,
    path,
    context,
  ))
  let #(element, state) = unify.fresh(source.state)
  let source = Inferred(..source, state:)
  let checked = case unify.apply(source.type_, state) {
    monotype.Variable(_) | monotype.ListType(_) ->
      require(
        source,
        monotype.ListType(element),
        span,
        ast.expression_span(iteration.iterable),
        path,
        "List iteration uses one homogeneous element type.",
      )
    monotype.ErrorType -> source
    type_ -> {
      let view = iterator_view(type_, state)
      case view {
        Ok(monotype.Nominal(module, name, _, [item])) -> {
          let interface = unify.interface(state, #(module, name))
          let contract = case interface {
            Ok(interface) ->
              list.find(interface.methods, fn(method) {
                method.name.name == "next"
              })
              |> result.map(fn(method) {
                nominal.instantiate_interface(method.type_, interface, [item])
              })
            Error(Nil) -> Error(Nil)
          }
          case contract {
            Ok(contract) -> {
              let contract_check =
                require(
                  inferred(contract, state),
                  monotype.FunctionType([], monotype.OptionType(element)),
                  span,
                  span,
                  path,
                  "Iterator(a).next must take no arguments and return Option(a).",
                )
              require(
                Inferred(..contract_check, type_: item),
                element,
                span,
                span,
                path,
                "Iteration elements use the declared interface argument.",
              )
            }
            Error(Nil) -> iteration_error(source, span, path)
          }
        }
        _ -> iteration_error(source, span, path)
      }
    }
  }
  let #(loop_type, state) = unify.fresh(checked.state)
  let before = state
  use pattern <- result.try(bind_pattern(
    iteration.pattern,
    element,
    environment,
    state,
    path,
  ))
  let loop_context = Context(..context, loop: Some(loop_type))
  use body_report <- result.try(block_type(
    body,
    pattern.environment,
    pattern.state,
    path,
    loop_context,
  ))
  let branch =
    ast.Branch(
      iteration.pattern,
      None,
      ast.BlockExpression(body),
      iteration.span,
    )
  let body_report = finish_loop(body_report, loop_type, span, path, True)
  let body_report =
    reject_pattern_escape(
      pattern,
      environment,
      element,
      before,
      body_report,
      loop_context,
      path,
      branch,
    )
  let coverage = case
    diagnostic.has_errors(list.append(checked.diagnostics, pattern.diagnostics))
  {
    True -> []
    False ->
      exhaustiveness.check_in(
        unify.apply(element, body_report.state),
        [branch],
        path,
        ast.pattern_span(iteration.pattern),
        body_report.state,
      )
      |> list.map(fn(issue) {
        diagnostic.Diagnostic(
          ..issue,
          title: "iteration pattern must match every element",
          conclusion: "Use an irrefutable loop pattern and match inside the body to select elements.",
          suggestions: [],
        )
      })
  }
  Ok(
    Inferred(
      ..body_report,
      diagnostics: list.flatten([
        checked.diagnostics,
        pattern.diagnostics,
        body_report.diagnostics,
        coverage,
      ]),
    ),
  )
}

fn iteration_error(source: Inferred, span: Span, path: String) -> Inferred {
  Inferred(
    ..source,
    type_: monotype.ErrorType,
    diagnostics: list.append(source.diagnostics, [
      diagnostic.error("type.not_iterable", "value is not iterable")
      |> diagnostic.primary(
        location.new(path, span),
        "Expected a List or a value explicitly implementing iterator.Iterator(a).",
      ),
    ]),
  )
}

/// Combine break-value constraints and distinguish effect loops from value-
/// producing loops.
///
/// ```text
/// effect loop result -> Nil; explicit compatible breaks may produce Int
/// ```
fn finish_loop(
  report: Inferred,
  loop: Type,
  span: Span,
  path: String,
  exhausted: Bool,
) -> Inferred {
  let breaks = unify.loop_breaks(report.state, loop)
  let #(state, evidence) = case breaks {
    [] -> #(report.state, span)
    [first, ..] -> #(
      join_into(
        loop,
        list.map(breaks, fn(value) { value.0 }),
        first.1,
        path,
        report.state,
      ),
      first.1,
    )
  }
  let report =
    list.fold(breaks, Inferred(..report, state:), fn(report, value) {
      let checked =
        require(
          inferred(value.0, report.state),
          loop,
          evidence,
          value.1,
          path,
          "Every break from this loop must produce a compatible type.",
        )
      Inferred(
        ..report,
        state: checked.state,
        diagnostics: list.append(report.diagnostics, checked.diagnostics),
      )
    })
  let report = case breaks, exhausted {
    [], True ->
      require(
        Inferred(..report, type_: monotype.NilType),
        loop,
        span,
        span,
        path,
        "An effect-only iteration loop returns Nil when exhausted.",
      )
    _, _ -> report
  }
  Inferred(..report, type_: case diagnostic.has_errors(report.diagnostics) {
    True -> monotype.ErrorType
    False -> unify.apply(loop, report.state)
  })
}

/// Recognize the supported Iterator interface identities, including their
/// package-qualified forms. A method named next alone is not the protocol.
///
/// ```text
/// declared iterator.Iterator(a) -> iterable view; unrelated next method -> no view
/// ```
fn iterator_view(value: Type, state: unify.State) -> Result(Type, Nil) {
  case value {
    monotype.Nominal(module, "Iterator", monotype.InterfaceKind, _) ->
      case string.split(module, "/") {
        ["iterator"]
        | ["$package", _, "iterator"]
        | ["pooka", "iterator"]
        | ["$package", _, "pooka", "iterator"] -> Ok(value)
        _ -> Error(Nil)
      }
    monotype.Nominal(module, name, _, arguments) -> {
      use class <- result.try(unify.class(state, #(module, name)))
      list.find_map(class.interfaces, fn(view) {
        iterator_view(
          nominal.instantiate(unify.apply(view, state), class, arguments),
          state,
        )
      })
    }
    _ -> Error(Nil)
  }
}

fn enum_subject(
  subject: ast.Expression,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(nominal.Enum, Nil) {
  case subject {
    ast.TypeName(name, _) ->
      case dict.get(environment, name) {
        Ok(EnumBinding(identity)) -> unify.enum(state, identity)
        _ -> Error(Nil)
      }
    ast.FieldAccess(ast.Variable(alias, _), name, _) ->
      case dict.get(environment, alias) {
        Ok(ModuleBinding(..)) -> unify.named_enum(state, path, alias, name.name)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn enum_through_module(
  subject: ast.Expression,
  name: ast.Name,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(nominal.Identity, Nil) {
  case subject {
    ast.Variable(alias, _) ->
      case dict.get(environment, alias) {
        Ok(ModuleBinding(..)) ->
          unify.named_enum(state, path, alias, name.name)
          |> result.map(nominal.enum_identity)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn enum_subject_of(
  callee: ast.Expression,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(#(nominal.Enum, ast.Name), Nil) {
  case callee {
    ast.FieldAccess(subject, variant, _) ->
      enum_subject(subject, environment, state, path)
      |> result.map(fn(enum) { #(enum, variant) })
    _ -> Error(Nil)
  }
}

fn enum_variant(
  enum: nominal.Enum,
  variant: ast.Name,
  state: unify.State,
  path: String,
) -> Inferred {
  case list.contains(nominal.variants(enum), variant.name) {
    True -> inferred(nominal.enum_type(enum), state)
    False ->
      Inferred(monotype.ErrorType, state, [
        unknown_variant(enum, variant, path),
      ])
  }
}

fn unknown_variant(
  enum: nominal.Enum,
  variant: ast.Name,
  path: String,
) -> Diagnostic {
  let name = enum.source.name.name
  let variants = nominal.variants(enum)
  let base =
    diagnostic.error("type.unknown_enum_variant", "unknown enum variant")
    |> diagnostic.primary(
      location.new(path, variant.span),
      "`" <> name <> "` has no variant named `" <> variant.name <> "`",
    )
    |> diagnostic.conclusion(
      "The variants of `"
      <> name
      <> "` are "
      <> string.join(list.map(variants, fn(v) { "`" <> v <> "`" }), ", ")
      <> ".",
    )
  case text.closest(variant.name, list.sort(variants, string.compare)) {
    Some(suggestion) ->
      diagnostic.help(
        base,
        "Did you mean `" <> name <> "." <> suggestion <> "`?",
      )
    None -> base
  }
}

/// Check arguments and result type for a declared enum variant constructor.
///
/// ```text
/// variant constructor -> enum type under the current type arguments
/// ```
fn enum_call(
  enum: nominal.Enum,
  variant: ast.Name,
  callee: ast.Expression,
  arguments: List(ast.Expression),
  span: Span,
  state: unify.State,
  path: String,
) -> Inferred {
  let value = enum_variant(enum, variant, state, path)
  let callee_span = ast.expression_span(callee)
  let selected = enum.source.name.name <> "." <> variant.name
  let call =
    diagnostic.error("type.enum_variant_call", "enum variant called")
    |> diagnostic.primary(
      location.new(path, location.Span(callee_span.end, span.end)),
      case arguments {
        [] -> "remove these parentheses"
        _ -> "enum variants carry no data"
      },
    )
    |> diagnostic.conclusion(
      "`"
      <> selected
      <> "` is a value, not a constructor, so it is used without parentheses.",
    )
    |> diagnostic.help("Write `" <> selected <> "`.")
  Inferred(..value, diagnostics: list.append(value.diagnostics, [call]))
}

fn enum_as_value(
  identity: nominal.Identity,
  span: Span,
  state: unify.State,
  path: String,
) -> Diagnostic {
  let example = case unify.enum(state, identity) {
    Ok(enum) ->
      case nominal.variants(enum) {
        [first, ..] -> " such as `" <> identity.1 <> "." <> first <> "`"
        [] -> ""
      }
    Error(Nil) -> ""
  }
  diagnostic.error("type.enum_as_value", "enum used as a value")
  |> diagnostic.primary(
    location.new(path, span),
    "`" <> identity.1 <> "` is an enum type",
  )
  |> diagnostic.conclusion("Select one of its variants" <> example <> ".")
}

/// Check an enum variant pattern using its declared enum identity, not a
/// coincidentally equal spelling.
///
/// ```text
/// Order.Less pattern -> subject must have the Order enum type
/// ```
fn enum_pattern(
  qualifier: String,
  enum_name: String,
  variant: ast.Name,
  span: Span,
  subject: Type,
  environment: Environment,
  state: unify.State,
  path: String,
) -> PatternReport {
  case unify.named_enum(state, path, qualifier, enum_name) {
    Error(Nil) ->
      PatternReport(
        environment,
        state,
        [
          diagnostic.error("type.not_an_enum", "pattern does not name an enum")
          |> diagnostic.primary(
            location.new(path, span),
            "`" <> enum_name <> "` is not an enum",
          )
          |> diagnostic.conclusion(
            "`Name.Variant` patterns match enum variants. Classes are matched with `Name(...)`.",
          ),
        ],
        None,
      )
    Ok(enum) -> {
      let checked =
        require(
          inferred(subject, state),
          nominal.enum_type(enum),
          span,
          span,
          path,
          "The enum pattern must match the subject's type.",
        )
      let variant = case list.contains(nominal.variants(enum), variant.name) {
        True -> []
        False -> [unknown_variant(enum, variant, path)]
      }
      PatternReport(
        environment,
        checked.state,
        list.append(checked.diagnostics, variant),
        None,
      )
    }
  }
}

/// Every door in a shared arm must bring the same names into the room.
/// Check each pattern in its own lexical scope, then join the views available
/// to the single guard and body. Missing names are poisoned to avoid cascades.
///
/// ```pooka
/// [name] | ["greet", name] -> name
/// ```
fn bind_alternatives(
  values: List(ast.Pattern),
  span: Span,
  subject: Type,
  environment: Environment,
  state: unify.State,
  path: String,
) -> Result(PatternReport, Unsupported) {
  use #(reports, state) <- result.try(
    list.try_fold(values, #([], state), fn(acc, value) {
      use report <- result.try(bind_pattern(
        value,
        subject,
        environment,
        acc.1,
        path,
      ))
      Ok(#([#(value, report), ..acc.0], report.state))
    }),
  )
  let reports = list.reverse(reports)
  let names = ast.pattern_bindings(ast.AlternativePattern(values, span))
  let #(bindings, state, diagnostics) =
    list.fold(names, #(environment, state, []), fn(acc, name) {
      let #(bindings, state, diagnostics) = acc
      let types =
        list.filter_map(reports, fn(pair) {
          case
            list.any(ast.pattern_bindings(pair.0), fn(bound) {
              bound.name == name.name
            })
          {
            False -> Error(Nil)
            True ->
              case dict.get(pair.1.environment, name.name) {
                Ok(Binding(bound_scheme, _)) ->
                  Ok(scheme.instantiate(bound_scheme, state).0)
                _ -> Error(Nil)
              }
          }
        })
      let complete = list.length(types) == list.length(values)
      let joined = unify.join(state, types)
      let #(type_, state, diagnostics) = case complete, joined {
        True, Ok(type_) -> {
          let origin =
            unify.Origin(
              location.new(path, name.span),
              location.new(path, span),
              "A shared pattern binding must have compatible types in every alternative.",
            )
          case
            list.try_fold(types, state, fn(state, found) {
              unify.subsume(type_, found, origin, state)
            })
          {
            Ok(state) -> #(unify.apply(type_, state), state, diagnostics)
            Error(_) -> #(monotype.ErrorType, state, [
              alternative_binding_error(path, span, name.name, False),
              ..diagnostics
            ])
          }
        }
        True, Error(_) -> {
          let assert [first, ..rest] = types
          let origin =
            unify.Origin(
              location.new(path, name.span),
              location.new(path, span),
              "A shared pattern binding must have compatible types in every alternative.",
            )
          let unified =
            list.try_fold(rest, state, fn(state, type_) {
              unify.unify(first, type_, origin, state)
            })
          case unified {
            Ok(state) -> #(unify.apply(first, state), state, diagnostics)
            Error(_) -> #(monotype.ErrorType, state, [
              alternative_binding_error(path, span, name.name, False),
              ..diagnostics
            ])
          }
        }
        False, _ -> #(monotype.ErrorType, state, [
          alternative_binding_error(path, span, name.name, True),
          ..diagnostics
        ])
      }
      #(
        dict.insert(
          bindings,
          name.name,
          Binding(scheme.monomorphic(type_), name.span),
        ),
        state,
        diagnostics,
      )
    })
  let matched = case
    list.try_map(reports, fn(pair) { option.to_result(pair.1.matched, Nil) })
  {
    Ok(types) ->
      case unify.join(state, types) {
        Ok(type_) -> Some(type_)
        Error(_) -> None
      }
    Error(_) -> None
  }
  Ok(PatternReport(
    bindings,
    state,
    list.append(
      list.flat_map(reports, fn(pair) { pair.1.diagnostics }),
      diagnostics,
    ),
    matched,
  ))
}

/// Keep a missing binding distinct from an incompatible view of that binding.
/// Both errors belong to the arm header, rather than its otherwise valid body.
///
/// ```text
/// [x] | [] -> missing x; #(x, _) | #(_, x) -> incompatible Int/String
/// ```
fn alternative_binding_error(
  path: String,
  span: Span,
  name: String,
  missing: Bool,
) -> Diagnostic {
  diagnostic.error(
    "type.alternative_binding",
    "incompatible pattern alternatives",
  )
  |> diagnostic.primary(location.new(path, span), case missing {
    True -> "`" <> name <> "` is not bound in every alternative"
    False -> "`" <> name <> "` has incompatible types across alternatives"
  })
  |> diagnostic.conclusion(
    "Every alternative must bind the same names with compatible types before sharing a guard and body.",
  )
}

/// A reusable value may be generalized; an expression which runs code may
/// capture one freshly allocated cell and must keep that cell's type fixed.
///
/// ```pooka
/// let identity = fn(value) { value } // polymorphic function
/// let inbox = new_subject()         // one mailbox, one protocol
/// let factory = fn() { new_subject() } // each call makes a fresh mailbox
/// ```
fn non_expansive(value: ast.Expression) -> Bool {
  case value {
    ast.IntLiteral(..)
    | ast.FloatLiteral(..)
    | ast.StringLiteral(..)
    | ast.BoolLiteral(..)
    | ast.NilLiteral(..)
    | ast.Variable(..)
    | ast.TypeName(..)
    | ast.AnonymousFunction(..) -> True
    ast.ListExpression(values, _) | ast.TupleExpression(values, _) ->
      list.all(values, non_expansive)
    ast.ListSpread(values, tail, _) ->
      list.all(values, non_expansive) && non_expansive(tail)
    ast.FieldAccess(subject, _, _) | ast.TupleAccess(subject, _, _, _) ->
      non_expansive(subject)
    ast.Call(ast.TypeName(name, _), arguments, _) ->
      list.contains(["Some", "Ok", "Error"], name)
      && list.all(arguments, non_expansive)
    _ -> False
  }
}

/// Ordinary matches infer a common result; a contextual interface match checks
/// each branch against the written view, with the same narrowing and coverage.
fn match_expected(
  subject: ast.Expression,
  branches: List(ast.Branch),
  span: Span,
  environment: Environment,
  state: unify.State,
  path: String,
  context: Context,
  expected: Option(Type),
) -> Result(Inferred, Unsupported) {
  let subject_expression = subject
  let subject_span = ast.expression_span(subject)
  use subject <- result.try(expression_type(
    subject,
    environment,
    state,
    path,
    context,
  ))
  let #(result_type, state) = case expected {
    Some(type_) -> #(type_, subject.state)
    None -> unify.fresh(subject.state)
  }
  let evidence = case branches {
    [first, ..] -> ast.expression_span(first.body)
    [] -> span
  }
  use #(report, bodies) <- result.try(
    list.try_fold(
      branches,
      #(Inferred(result_type, state, subject.diagnostics), []),
      fn(acc, branch) {
        let #(report, bodies) = acc
        let branch_state = report.state
        use pattern <- result.try(bind_pattern(
          branch.pattern,
          subject.type_,
          environment,
          report.state,
          path,
        ))
        let branch_environment =
          narrow_subject(subject_expression, branch.pattern, pattern)
        use guard <- result.try(case branch.guard {
          None -> Ok(inferred(monotype.BoolType, pattern.state))
          Some(guard) ->
            expression_type(
              guard,
              branch_environment,
              pattern.state,
              path,
              Context(..context, region: Guard),
            )
            |> result.map(require(
              _,
              monotype.BoolType,
              branch.span,
              ast.expression_span(guard),
              path,
              "A match guard must evaluate to Bool.",
            ))
        })
        use body <- result.try(expression_expected(
          branch.body,
          expected,
          branch_environment,
          guard.state,
          path,
          context,
        ))
        let body =
          reject_pattern_escape(
            pattern,
            environment,
            subject.type_,
            branch_state,
            body,
            context,
            path,
            branch,
          )
        Ok(
          #(
            Inferred(
              result_type,
              body.state,
              list.flatten([
                report.diagnostics,
                pattern.diagnostics,
                guard.diagnostics,
                body.diagnostics,
              ]),
            ),
            [#(body.type_, ast.expression_span(branch.body)), ..bodies],
          ),
        )
      },
    ),
  )

  let bodies = list.reverse(bodies)
  let report =
    Inferred(
      ..report,
      state: join_into(
        result_type,
        list.map(bodies, fn(body) { body.0 }),
        evidence,
        path,
        report.state,
      ),
    )
  let report =
    list.fold(bodies, report, fn(report, body) {
      let checked =
        require(
          Inferred(body.0, report.state, []),
          result_type,
          evidence,
          body.1,
          path,
          "All match branches must produce compatible types.",
        )
      Inferred(
        result_type,
        checked.state,
        list.append(report.diagnostics, checked.diagnostics),
      )
    })
  let coverage = case diagnostic.has_errors(report.diagnostics) {
    True -> []
    False ->
      exhaustiveness.check_in(
        unify.apply(subject.type_, report.state),
        branches,
        path,
        subject_span,
        report.state,
      )
  }
  Ok(Inferred(..report, diagnostics: list.append(report.diagnostics, coverage)))
}
