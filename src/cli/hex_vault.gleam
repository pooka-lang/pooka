//// Keep the key in a locked drawer between visits.
////
//// A Hex API key typed at the prompt can be saved for later publishes,
//// encrypted with a local password, as Mix and Gleam do. The file lives in
//// the user's config folder and is never written in the clear. Storage is
//// injectable, so tests never touch the author's real saved key.
////
//// ```text
//// first publish: API key -> accepted -> local password -> sealed file
//// next publish:  local password -> key
//// ```

// SPDX-License-Identifier: Apache-2.0

/// Where a saved key is kept, and how hard its password is to guess from a
/// stolen file.
pub type Vault {
  Vault(
    location: String,
    read: fn() -> Result(BitArray, Nil),
    write: fn(BitArray) -> Result(Nil, String),
    forget: fn() -> Result(Bool, String),
    iterations: Int,
  )
}

/// PBKDF2-SHA256 rounds for a new file, as OWASP recommends.
pub const iterations = 600_000

/// The author's saved key, in Pooka's folder under the user config directory.
pub fn system() -> Vault {
  at(path())
}

/// A vault in a chosen file.
pub fn at(location: String) -> Vault {
  Vault(
    location,
    fn() { read(location) },
    fn(bytes) { write(location, bytes) },
    fn() { delete(location) },
    iterations,
  )
}

/// A vault that holds nothing and saves nothing, for captured commands.
pub fn none() -> Vault {
  Vault(
    "",
    fn() { Error(Nil) },
    fn(_) { Error("This command can't save keys.") },
    fn() { Ok(False) },
    iterations,
  )
}

/// Encrypt `key` under `password`.
@external(erlang, "pooka_vault_ffi", "seal")
pub fn seal(key: String, password: String, iterations: Int) -> BitArray

/// Decrypt a sealed key. A wrong password and a damaged file both fail.
@external(erlang, "pooka_vault_ffi", "open")
pub fn open(sealed: BitArray, password: String) -> Result(String, Nil)

@external(erlang, "pooka_vault_ffi", "path")
fn path() -> String

@external(erlang, "pooka_vault_ffi", "read")
fn read(path: String) -> Result(BitArray, Nil)

@external(erlang, "pooka_vault_ffi", "write")
fn write(path: String, bytes: BitArray) -> Result(Nil, String)

@external(erlang, "pooka_vault_ffi", "delete")
fn delete(path: String) -> Result(Bool, String)
