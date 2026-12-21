//// Start at the porch and let the command layer answer the knock.
////
//// Provide the compiler version and executable entrypoint. Argument handling,
//// terminal detection and exit behavior belong to the CLI modules rather than
//// this small boot function.
////
//// ```text
//// pooka --help -> cli.cli(version)
//// ```

// SPDX-License-Identifier: Apache-2.0

import cli/cli

pub const version = "0.7.0"

pub fn main() -> Nil {
  run_cli(fn() { cli.cli(version) })
}

@external(erlang, "pooka_entry_ffi", "run")
fn run_cli(command: fn() -> Nil) -> Nil
