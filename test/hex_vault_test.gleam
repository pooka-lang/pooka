//// Lock the drawer, and make sure only the right key opens it.
////
//// A Hex API key typed at the prompt can be saved between publishes,
//// encrypted with a local password. A wrong password or a damaged file must
//// never yield a key, and every test uses its own file, never the author's.

import builder/publish
import cli/command
import cli/commands/publish as publish_command
import cli/hex_vault
import cli/publish_session as session
import gleam/bit_array
import gleam/list
import gleam/string
import simplifile
import support

// Few rounds keep the tests quick; real files use hex_vault.iterations.
const rounds = 1000

pub fn a_sealed_key_opens_only_with_its_password_test() {
  let sealed = hex_vault.seal("hex-key", "local password", rounds)
  assert hex_vault.open(sealed, "local password") == Ok("hex-key")
  assert hex_vault.open(sealed, "wrong password") == Error(Nil)
  // The key is not in the file in the clear.
  assert !string.contains(string.inspect(sealed), "hex-key")
  // Two seals of the same key differ, through their salt and nonce.
  assert hex_vault.seal("hex-key", "local password", rounds) != sealed
}

pub fn a_damaged_file_never_opens_test() {
  let sealed = hex_vault.seal("hex-key", "local password", rounds)
  let size = bit_array.byte_size(sealed)
  let assert Ok(head) = bit_array.slice(sealed, 0, size - 1)
  let assert Ok(<<last>>) = bit_array.slice(sealed, size - 1, 1)
  let changed = { last + 1 } % 256
  let flipped = bit_array.append(head, <<changed>>)
  assert hex_vault.open(flipped, "local password") == Error(Nil)
  assert hex_vault.open(<<"not a key file">>, "local password") == Error(Nil)
  // A damaged round count can't make Pooka derive for ever.
  assert hex_vault.open(
      <<"POOKAHEXKEY1", 4_000_000_000:32, 0:size(352)>>,
      "local password",
    )
    == Error(Nil)
}

pub fn a_saved_file_is_private_and_can_be_forgotten_test() {
  use directory <- support.with_directory("hex_vault_file")
  let vault = hex_vault.at(directory <> "/config/hex-key")
  assert vault.read() == Error(Nil)
  let sealed = hex_vault.seal("hex-key", "pw", rounds)
  assert vault.write(sealed) == Ok(Nil)
  assert vault.read() == Ok(sealed)
  let assert Ok(info) = simplifile.file_info(directory <> "/config/hex-key")
  assert info.mode % 512 == 0o600
  assert vault.forget() == Ok(True)
  assert vault.forget() == Ok(False)
  assert vault.read() == Error(Nil)
}

/// An interaction whose hidden prompts answer in turn and record what they
/// asked.
fn answering(answers: List(String), confirm: Bool) {
  let asked = new()
  put(asked, [])
  let queue = new()
  put(queue, answers)
  let io =
    session.Interaction(
      fn() { True },
      fn(prompt) {
        put(asked, list.append(get(asked), [prompt]))
        case get(queue) {
          [next, ..rest] -> {
            put(queue, rest)
            Ok(next)
          }
          [] -> Error("cancelled")
        }
      },
      fn(_) { confirm },
      fn(_) { Nil },
    )
  #(io, fn() { get(asked) })
}

fn saved(directory: String, key: String, password: String) -> hex_vault.Vault {
  let vault =
    hex_vault.Vault(..hex_vault.at(directory <> "/hex-key"), iterations: rounds)
  let assert Ok(Nil) = vault.write(hex_vault.seal(key, password, rounds))
  vault
}

pub fn a_saved_key_is_unlocked_instead_of_asked_for_test() {
  use directory <- support.with_directory("hex_vault_unlock")
  let vault = saved(directory, "saved-key", "pw")
  let #(io, asked) = answering(["pw"], False)
  let assert Ok(state) = session.start_with_vault("", "", True, io, vault)
  assert session.key(state) == "saved-key"
  let assert [prompt] = asked()
  assert string.contains(prompt, "Local password")
  // A configured key wins without any prompt.
  let #(quiet, none_asked) = answering([], False)
  let assert Ok(state) =
    session.start_with_vault("env-key", "", True, quiet, vault)
  assert session.key(state) == "env-key"
  assert none_asked() == []
  // And a non-interactive publish never offers the saved key.
  assert session.start_with_vault("", "", False, quiet, vault)
    == Error(session.missing_key)
}

pub fn a_wrong_password_falls_back_to_the_api_key_test() {
  use directory <- support.with_directory("hex_vault_wrong")
  let vault = saved(directory, "saved-key", "pw")
  let #(io, asked) = answering(["nope", "typed-key"], False)
  let assert Ok(state) = session.start_with_vault("", "", True, io, vault)
  assert session.key(state) == "typed-key"
  let assert [_, prompt] = asked()
  assert string.contains(prompt, "Hex API key")
}

fn publish(directory: String, io: session.Interaction, vault: hex_vault.Vault) {
  support.write(
    directory <> "/pooka.toml",
    "name = \"app\"\nversion = \"0.1.0\"\ndescription = \"A useful library\"\nlicences = [\"MIT\"]\n",
  )
  support.write(
    directory <> "/src/value.pooka",
    "module value\nanswer() { 42 }",
  )
  support.write(
    directory <> "/README.md",
    "# An actual package\nThis library returns an answer.\n",
  )
  let sent = new()
  put(sent, [])
  let outcome =
    publish_command.run_with_vault(
      [],
      command.Environment(..command.plain(directory), inherit_stdio: True),
      fn(_) { True },
      fn() { "" },
      fn() { "" },
      fn(_, key, _, _) {
        put(sent, [key, ..get(sent)])
        Ok(publish.Published)
      },
      io,
      fn(_, _) { panic },
      fn() { Nil },
      vault,
    )
  #(outcome, list.unique(get(sent)))
}

// The first publish asks for the key and offers to save it; the next one asks
// only for the local password and sends the same key.
pub fn a_typed_key_can_be_saved_for_the_next_publish_test() {
  use directory <- support.with_directory("hex_vault_publish")
  let vault =
    hex_vault.Vault(..hex_vault.at(directory <> "/hex-key"), iterations: rounds)
  let #(first, _) = answering(["typed-key", "pw", "pw"], True)
  let #(outcome, sent) = publish(directory, first, vault)
  assert outcome.status == 0
  assert sent == ["typed-key"]
  let assert Ok(sealed) = vault.read()
  assert hex_vault.open(sealed, "pw") == Ok("typed-key")
  let #(second, asked) = answering(["pw"], False)
  let #(outcome, sent) = publish(directory, second, vault)
  assert outcome.status == 0
  assert sent == ["typed-key"]
  let assert [prompt] = asked()
  assert string.contains(prompt, "Local password")
}

pub fn mismatched_passwords_save_nothing_test() {
  use directory <- support.with_directory("hex_vault_mismatch")
  let vault =
    hex_vault.Vault(..hex_vault.at(directory <> "/hex-key"), iterations: rounds)
  let #(io, _) = answering(["typed-key", "pw", "other"], True)
  let #(outcome, _) = publish(directory, io, vault)
  assert outcome.status == 0
  assert vault.read() == Error(Nil)
}

pub fn forget_key_removes_the_saved_key_test() {
  use directory <- support.with_directory("hex_vault_forget")
  let vault = saved(directory, "saved-key", "pw")
  let forget = fn() {
    publish_command.run_with_vault(
      ["--forget-key"],
      command.plain(directory),
      fn(_) { panic },
      fn() { panic },
      fn() { panic },
      fn(_, _, _, _) { panic },
      session.Interaction(
        fn() { panic },
        fn(_) { panic },
        fn(_) { panic },
        fn(_) { panic },
      ),
      fn(_, _) { panic },
      fn() { panic },
      vault,
    )
  }
  assert forget().stdout == "Removed the saved Hex key.\n"
  assert forget().stdout == "No Hex key was saved.\n"
}

type Cell

@external(erlang, "publish_staging_test_ffi", "new")
fn new() -> Cell

@external(erlang, "publish_staging_test_ffi", "put")
fn put(cell: Cell, value: List(String)) -> Nil

@external(erlang, "publish_staging_test_ffi", "get")
fn get(cell: Cell) -> List(String)
