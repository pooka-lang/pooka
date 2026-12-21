//// Let the author inspect the parcel before it leaves the porch.
////
//// Dry runs and real publication share preparation and a file/dependency preview.
//// A captured command environment never reads stdin or sends an upload unless
//// --yes was explicitly supplied. Interactive keys live only for one invocation.
////
//// Hex may hold an upload for approval. `--wait` then waits in the terminal
//// until an owner approves, rejects or lets it expire.
////
//// A key typed at the prompt can be saved for later publishes, encrypted with
//// a local password; `--forget-key` removes it.
////
//// ```sh
//// pooka publish --dry-run
//// pooka publish --docs-only
//// pooka publish --wait
//// pooka publish --forget-key
//// ```

// SPDX-License-Identifier: Apache-2.0

import builder/publish
import cli/command.{type Environment, type Outcome, Info, Outcome}
import cli/commands/build as build_command
import cli/hex_vault
import cli/publish_session
import diagnostics/diagnostic
import diagnostics/render
import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import project/hexdocs

pub const info =
  Info(
    name: "publish",
    arguments: "[options]",
    summary: "Prepare or publish a package and documentation to Hex",
  )

pub fn run(arguments: List(String), environment: Environment) -> Outcome {
  run_with_vault(
    arguments,
    environment,
    publish.confirm,
    publish.api_key,
    publish_session.otp,
    publish_session.post,
    publish_session.system(),
    publish.staged_status,
    fn() { sleep(5000) },
    hex_vault.system(),
  )
}

/// Keep consent and transport injectable. Tests can inspect every request
/// without borrowing the author's credentials or contacting the registry.
pub fn run_with(
  arguments: List(String),
  environment: Environment,
  confirm: fn(String) -> Bool,
  key: fn() -> String,
  send: publish.Upload,
) -> Outcome {
  run_with_interaction(
    arguments,
    environment,
    confirm,
    key,
    fn() { "" },
    fn(url, key, _, body) {
      send(url, key, body)
      |> result.map_error(publish_session.TransportFailure)
    },
    publish_session.Interaction(
      fn() { True },
      fn(_) { Error(publish_session.missing_key) },
      fn(_) { False },
      fn(_) { Nil },
    ),
  )
}

/// Keep terminal detection and hidden input injectable alongside the transport.
/// Captured commands, --yes and redirected input never ask for credentials.
pub fn run_with_interaction(
  arguments: List(String),
  environment: Environment,
  confirm: fn(String) -> Bool,
  key: fn() -> String,
  otp: fn() -> String,
  send: publish_session.Transport,
  io: publish_session.Interaction,
) -> Outcome {
  run_with_waiting(
    arguments,
    environment,
    confirm,
    key,
    otp,
    send,
    io,
    publish.staged_status,
    fn() { sleep(5000) },
  )
}

/// Keep the status reads and the pause between them injectable too, so a
/// test can wait for an approval without contacting Hex or sleeping.
pub fn run_with_waiting(
  arguments: List(String),
  environment: Environment,
  confirm: fn(String) -> Bool,
  key: fn() -> String,
  otp: fn() -> String,
  send: publish_session.Transport,
  io: publish_session.Interaction,
  poll: publish.Poll,
  pause: fn() -> Nil,
) -> Outcome {
  run_with_vault(
    arguments,
    environment,
    confirm,
    key,
    otp,
    send,
    io,
    poll,
    pause,
    hex_vault.none(),
  )
}

/// The full command, with the saved-key storage injectable too. Only `run`
/// reaches the author's real saved key; every test helper passes a vault of
/// its own.
pub fn run_with_vault(
  arguments: List(String),
  environment: Environment,
  confirm: fn(String) -> Bool,
  key: fn() -> String,
  otp: fn() -> String,
  send: publish_session.Transport,
  io: publish_session.Interaction,
  poll: publish.Poll,
  pause: fn() -> Nil,
  vault: hex_vault.Vault,
) -> Outcome {
  case arguments {
    ["--forget-key"] -> forget_key(vault, environment)
    _ ->
      publish_with(
        arguments,
        environment,
        confirm,
        key,
        otp,
        send,
        io,
        poll,
        pause,
        vault,
      )
  }
}

fn forget_key(vault: hex_vault.Vault, environment: Environment) -> Outcome {
  case vault.forget() {
    Ok(True) -> Outcome("Removed the saved Hex key.\n", "", 0)
    Ok(False) -> Outcome("No Hex key was saved.\n", "", 0)
    Error(detail) -> failure(detail, environment)
  }
}

fn publish_with(
  arguments: List(String),
  environment: Environment,
  confirm: fn(String) -> Bool,
  key: fn() -> String,
  otp: fn() -> String,
  send: publish_session.Transport,
  io: publish_session.Interaction,
  poll: publish.Poll,
  pause: fn() -> Nil,
  vault: hex_vault.Vault,
) -> Outcome {
  let valid = ["--dry-run", "--yes", "--replace", "--docs-only", "--wait"]
  case
    list.all(arguments, fn(arg) { list.contains(valid, arg) })
    && list.length(arguments) == list.length(list.unique(arguments))
    && !{
      list.contains(arguments, "--replace")
      && list.contains(arguments, "--docs-only")
    }
  {
    False ->
      failure(
        "Usage: pooka publish [--dry-run] [--yes] [--wait] [--replace | --docs-only]\n       pooka publish --forget-key",
        environment,
      )
    True -> {
      let prepared = publish.prepare(environment.working_directory)
      case prepared {
        Error(error) -> build_command.failure(error, environment)
        Ok(report) -> {
          let preview =
            publish.preview(report)
            <> case
              list.contains(arguments, "--docs-only"),
              list.contains(arguments, "--replace")
            {
              True, _ ->
                "\nPublication: documentation only; the package is unchanged.\n"
              _, True ->
                "\nPublication: replace this package version and its documentation, if Hex permits it.\n"
              _, _ -> ""
            }
          let warnings =
            render.render_all(
              report.diagnostics,
              report.sources,
              environment.stderr,
              diagnostic.Quiet,
            )
          let live_warnings =
            environment.inherit_stdio && !list.contains(arguments, "--dry-run")
          case live_warnings && warnings != "" {
            True -> io.notice(warnings)
            False -> Nil
          }
          let outcome = case list.contains(arguments, "--dry-run") {
            True -> Outcome(preview, "", 0)
            False -> {
              let automatic = list.contains(arguments, "--yes")
              let interactive =
                !automatic && environment.inherit_stdio && io.terminal()
              let approved = automatic || { interactive && confirm(preview) }
              // The interactive confirmation already printed the file preview.
              let output_preview = case interactive {
                True -> ""
                False -> preview
              }
              case approved {
                False ->
                  Outcome(
                    output_preview
                      <> "\nNot publishing. Use --yes for non-interactive publication.\n",
                    "",
                    0,
                  )
                True -> {
                  let docs_only = list.contains(arguments, "--docs-only")
                  case
                    publish_session.start_with_vault(
                      key(),
                      otp(),
                      interactive,
                      io,
                      vault,
                    )
                    |> result.try(fn(session) {
                      publish.upload_with_session(
                        report,
                        session,
                        list.contains(arguments, "--replace"),
                        docs_only,
                        fn(url, session, body) {
                          publish_session.send(url, session, body, send, io)
                        },
                      )
                    })
                    |> result.map(fn(uploaded) {
                      // Hex accepted the key, so it is worth keeping.
                      publish_session.offer_to_remember(uploaded.1, io, vault)
                      uploaded
                    })
                  {
                    Error(detail) -> failure(detail, environment)
                    Ok(#([_, ..] as stagings, session)) -> {
                      let uploaded =
                        output_preview
                        <> "\nUploaded "
                        <> report.name
                        <> " "
                        <> report.version
                        <> case docs_only {
                          True -> " documentation"
                          False -> " package and documentation"
                        }
                        <> ".\nHex holds them for approval; they are not public yet.\n"
                        <> string.concat(list.map(stagings, approval_line))
                      case list.contains(arguments, "--wait") {
                        False ->
                          Outcome(
                            uploaded
                              <> "Hex stages releases published with an API key while the package's Staged publishing setting is on. Run with --wait to wait for the decision here.\n",
                            "",
                            0,
                          )
                        True -> {
                          io.notice(uploaded <> "Waiting for approval...\n")
                          case
                            list.try_each(stagings, fn(staging) {
                              publish.wait(
                                staging,
                                publish_session.key(session),
                                poll,
                                pause,
                              )
                            })
                          {
                            Error(detail) -> failure(detail, environment)
                            Ok(Nil) ->
                              Outcome(
                                "\nApproved. " <> published(report, docs_only),
                                "",
                                0,
                              )
                          }
                        }
                      }
                    }
                    Ok(#([], _)) ->
                      Outcome(
                        output_preview <> "\n" <> published(report, docs_only),
                        "",
                        0,
                      )
                  }
                }
              }
            }
          }
          Outcome(..outcome, stderr: case live_warnings {
            True -> outcome.stderr
            False -> warnings <> outcome.stderr
          })
        }
      }
    }
  }
}

fn failure(detail: String, environment: Environment) -> Outcome {
  diagnostic.error("publish.failed", "publication failed")
  |> diagnostic.conclusion(detail)
  |> render.render(dict.new(), environment.stderr)
  |> fn(text) { Outcome("", text, 1) }
}

fn published(report: publish.Report, docs_only: Bool) -> String {
  "Published "
  <> report.name
  <> " "
  <> report.version
  <> case docs_only {
    True -> " documentation"
    False -> " and documentation"
  }
  <> " to Hex.\nhttps://hex.pm/packages/"
  <> report.name
  <> "\n"
  <> hexdocs.url(report.name)
  <> "\n"
}

fn approval_line(staging: publish.Staging) -> String {
  "Approve at "
  <> staging.approval_url
  <> case staging.expires_at {
    "" -> ""
    expires -> " (expires at " <> expires <> ")"
  }
  <> "\n"
}

/// Mix's own wait reads the status every five seconds; so does this one.
@external(erlang, "timer", "sleep")
fn sleep(milliseconds: Int) -> Nil
