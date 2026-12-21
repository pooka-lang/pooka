//// Keep the key in the author's hand, and remember which parcel arrived.
////
//// A session carries ephemeral credentials and bounded retry budgets between
//// package and documentation uploads. Prompting and transport are injected so
//// tests never borrow an account or send a parcel to Hex.
////
//// ```text
//// confirmed publication -> environment key or hidden prompt -> one upload stage
//// 401 -> one new key -> retry that stage -> continue with the same session
//// ```

// SPDX-License-Identifier: Apache-2.0

import builder/publish
import cli/hex_vault
import gleam/list
import gleam/result
import gleam/string

pub type Failure {
  HttpFailure(status: Int, detail: String, verification: Bool)
  TransportFailure(detail: String)
}

pub type Transport =
  fn(String, String, String, BitArray) -> Result(publish.UploadState, Failure)

pub type Interaction {
  Interaction(
    terminal: fn() -> Bool,
    secret: fn(String) -> Result(String, String),
    confirm: fn(String) -> Bool,
    notice: fn(String) -> Nil,
  )
}

pub opaque type Session {
  Session(
    key: String,
    otp: String,
    interactive: Bool,
    key_retried: Bool,
    otp_retried: Bool,
    secrets: List(String),
    // The key was typed during this invocation, so it may be worth saving.
    entered: Bool,
  )
}

pub const key_help =
  "Create a Hex API key with API Read and Publish permissions.\nhttps://hex.pm/docs/keys\n"

pub const missing_key =
  "No Hex API key is configured. Set HEX_API_KEY (or HEXPM_API_KEY), or run `pooka publish` in an interactive terminal to enter a key securely."

/// The key the session ended with, after any replacement during the uploads.
/// A wait for approval reads the staged release with the same key.
pub fn key(session: Session) -> String {
  session.key
}

/// Read credentials only after the author has approved the prepared archives.
/// Entered keys stay inside this session, without changing the environment.
pub fn start(
  key: String,
  otp: String,
  interactive: Bool,
  io: Interaction,
) -> Result(Session, String) {
  start_with_vault(key, otp, interactive, io, hex_vault.none())
}

/// Like `start`, but an interactive publish without a configured key first
/// offers the key saved in `vault`, unlocked with the local password. Enter,
/// a wrong password or a damaged file falls back to asking for the API key.
///
/// ```text
/// HEX_API_KEY set -> that key, no prompt
/// saved key -> local password -> saved key
/// nothing saved -> API key prompt
/// ```
pub fn start_with_vault(
  key: String,
  otp: String,
  interactive: Bool,
  io: Interaction,
  vault: hex_vault.Vault,
) -> Result(Session, String) {
  let key = string.trim(key)
  use #(key, entered) <- result.try(case key, interactive {
    "", False -> Error(missing_key)
    "", True ->
      case unlock(vault, io) {
        Ok(saved) -> Ok(#(saved, False))
        Error(Nil) -> {
          io.notice("No Hex API key is configured.\n" <> key_help)
          read_secret(io, "Hex API key (hidden; Enter cancels): ")
          |> result.map(fn(key) { #(key, True) })
        }
      }
    _, _ -> Ok(#(key, False))
  })
  let otp = string.trim(otp)
  Ok(Session(key, otp, interactive, False, False, [key, otp], entered))
}

fn unlock(vault: hex_vault.Vault, io: Interaction) -> Result(String, Nil) {
  use sealed <- result.try(vault.read())
  use password <- result.try(
    io.secret("Local password for your saved Hex key (hidden; Enter skips): ")
    |> result.replace_error(Nil),
  )
  case hex_vault.open(sealed, password) {
    Ok(key) -> Ok(key)
    Error(Nil) -> {
      io.notice(
        "That password doesn't open the saved key, or the file is damaged.\n",
      )
      Error(Nil)
    }
  }
}

/// After a successful upload with a key typed in this invocation, offer to
/// save it for later publishes, encrypted with a new local password. Saving
/// never changes the outcome of the publish.
pub fn offer_to_remember(
  session: Session,
  io: Interaction,
  vault: hex_vault.Vault,
) -> Nil {
  case session.interactive && session.entered && vault.location != "" {
    False -> Nil
    True ->
      case
        io.confirm(
          "Remember this key for later publishes, encrypted with a local password? [y/N] ",
        )
      {
        False -> Nil
        True -> {
          let saved = {
            use password <- result.try(read_password(
              io,
              "New local password (hidden): ",
            ))
            use again <- result.try(read_password(
              io,
              "Repeat the local password (hidden): ",
            ))
            case password == again {
              False -> Error("The passwords didn't match.")
              True ->
                vault.write(hex_vault.seal(
                  session.key,
                  password,
                  vault.iterations,
                ))
            }
          }
          io.notice(case saved {
            Ok(Nil) ->
              "Saved the key in "
              <> vault.location
              <> ". Run `pooka publish --forget-key` to remove it.\n"
            Error(detail) -> detail <> " The key was not saved.\n"
          })
        }
      }
  }
}

/// Retry only explicit authentication challenges, once each per invocation.
/// A connection failure cannot tell us whether Hex accepted the request.
///
/// ```text
/// package succeeds -> docs return 401 -> replace key -> retry docs only
/// ```
pub fn send(
  url: String,
  session: Session,
  body: BitArray,
  transport: Transport,
  io: Interaction,
) -> Result(#(publish.UploadState, Session), String) {
  case transport(url, session.key, session.otp, body) {
    Ok(state) -> Ok(#(state, session))
    Error(HttpFailure(401, detail, False)) -> {
      let detail = redact(detail, session)
      case session.interactive && !session.key_retried {
        False ->
          Error(
            detail
            <> "\nCreate a new publishing key and update HEX_API_KEY (or HEXPM_API_KEY).",
          )
        True -> {
          io.notice(detail <> "\n" <> key_help)
          case io.confirm("Try another key? [y/N] ") {
            False ->
              Error("Publication cancelled; the rejected key was not reused.")
            True -> {
              use key <- result.try(read_secret(
                io,
                "New Hex API key (hidden; Enter cancels): ",
              ))
              io.notice(
                "The new key is used only for this invocation. Update any old environment key before publishing again.\n",
              )
              send(
                url,
                Session(
                  ..session,
                  key:,
                  key_retried: True,
                  entered: True,
                  secrets: [key, ..session.secrets],
                ),
                body,
                transport,
                io,
              )
            }
          }
        }
      }
    }
    Error(HttpFailure(_, detail, True)) -> {
      let detail = redact(detail, session)
      case session.interactive && !session.otp_retried {
        False ->
          Error(
            detail
            <> "\nHex requested verification. Set HEX_OTP to a fresh code and retry.",
          )
        True -> {
          io.notice(detail <> "\nHex requested a verification code.\n")
          use otp <- result.try(read_secret(
            io,
            "Verification code (hidden; Enter cancels): ",
          ))
          send(
            url,
            Session(..session, otp:, otp_retried: True, secrets: [
              otp,
              ..session.secrets
            ]),
            body,
            transport,
            io,
          )
        }
      }
    }
    Error(HttpFailure(status, detail, False)) -> {
      let detail = redact(detail, session)
      Error(case status {
        403 ->
          detail
          <> "\nThe key may lack publishing permission. Check its permissions in your Hex account settings."
        409 | 422 ->
          detail
          <> "\nIf this version already exists, use `pooka publish --docs-only` for documentation, or explicitly request `pooka publish --replace` within Hex's replacement window. Otherwise choose a new version in pooka.toml."
        _ -> detail
      })
    }
    Error(TransportFailure(detail)) ->
      Error(
        redact(detail, session)
        <> "\nThe upload result is uncertain. Inspect the release on hex.pm before resending the package; it may already have been accepted.",
      )
  }
}

fn read_password(io: Interaction, prompt: String) -> Result(String, String) {
  case io.secret(prompt) {
    Ok(password) if password != "" -> Ok(password)
    _ -> Error("No password was entered.")
  }
}

fn read_secret(io: Interaction, prompt: String) -> Result(String, String) {
  // Backends report only fixed errors: never include entered text in an error.
  use value <- result.try(io.secret(prompt))
  case string.trim(value) {
    "" -> Error("Publication cancelled; no credential was entered.")
    value -> Ok(value)
  }
}

fn redact(detail: String, session: Session) -> String {
  list.fold(session.secrets, detail, fn(detail, secret) {
    case secret {
      "" -> detail
      _ -> string.replace(detail, secret, "[redacted]")
    }
  })
}

pub fn system() -> Interaction {
  Interaction(terminal, secret, ask, notice)
}

@external(erlang, "pooka_publish_ffi", "terminal")
fn terminal() -> Bool

@external(erlang, "pooka_publish_ffi", "secret")
fn secret(prompt: String) -> Result(String, String)

@external(erlang, "pooka_publish_ffi", "ask")
fn ask(prompt: String) -> Bool

@external(erlang, "pooka_publish_ffi", "notice")
fn notice(message: String) -> Nil

@external(erlang, "pooka_publish_ffi", "request")
pub fn post(
  url: String,
  key: String,
  otp: String,
  body: BitArray,
) -> Result(publish.UploadState, Failure)

@external(erlang, "pooka_publish_ffi", "otp")
pub fn otp() -> String
