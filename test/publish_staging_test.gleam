//// Wait at the door until someone answers.
////
//// Since November 2026 Hex holds releases published with an API key until an
//// owner approves them. Keep what Hex says about a staged release, show when
//// it lapses, and let `pooka publish --wait` follow it to a decision. Every
//// request here is injected; nothing reaches Hex.

import builder/publish.{type Staging, Staging}
import cli/command
import cli/commands/publish as publish_command
import cli/publish_session as session
import gleam/list
import gleam/string
import support

@external(erlang, "pooka_publish_ffi", "response")
fn hex_response(
  status: Int,
  headers: List(#(String, String)),
  body: String,
) -> Result(publish.UploadState, String)

@external(erlang, "pooka_publish_ffi", "staged_reply")
fn staged_reply(body: String) -> Result(#(String, String), String)

const approval = "https://hex.pm/dashboard/staged-releases/hexpm/app/0.1.0"

const status = "https://hex.pm/api/staged-releases/42"

fn staged() -> Staging {
  Staging(approval, status, "2026-12-28T10:00:00Z", "abc123")
}

pub fn a_staged_reply_keeps_its_status_url_expiry_and_checksum_test() {
  let body =
    "{\"status\":\"staged\",\"html_url\":\""
    <> approval
    <> "\",\"url\":\""
    <> status
    <> "\",\"expires_at\":\"2026-12-28T10:00:00Z\",\"approval_checksum\":\"abc123\"}"
  assert hex_response(201, [], body) == Ok(publish.Staged(staged()))
}

// The status is read with the publishing key, so a status URL that leaves
// Hex's API is dropped, and terminal-bound fields with controls are cleared.
pub fn untrusted_staging_fields_are_dropped_test() {
  let body =
    "{\"status\":\"staged\",\"html_url\":\""
    <> approval
    <> "\",\"url\":\"https://other.invalid/api/staged-releases/42\",\"expires_at\":\"soon\\u001b[31m\",\"approval_checksum\":\"abc 123\"}"
  assert hex_response(201, [], body)
    == Ok(publish.Staged(Staging(approval, "", "", "")))
}

pub fn status_replies_are_read_test() {
  assert staged_reply(
      "{\"status\":\"approved\",\"approval_checksum\":\"abc123\"}",
    )
    == Ok(#("approved", "abc123"))
  assert staged_reply("{\"status\":\"staged\"}") == Ok(#("staged", ""))
  let assert Error(_) = staged_reply("not json")
}

/// A poll that answers with each status in turn and counts its reads.
fn answers(statuses: List(String)) {
  let table = ets_new()
  ets_put(table, statuses)
  fn(url, key) {
    assert url == status
    assert key == "fake-key"
    let assert [next, ..rest] = ets_get(table)
    ets_put(table, rest)
    Ok(#(next, "abc123"))
  }
}

pub fn waiting_pauses_until_approval_test() {
  let pauses = ets_new()
  ets_put(pauses, [])
  let pause = fn() { ets_put(pauses, ["pause", ..ets_get(pauses)]) }
  assert publish.wait(
      staged(),
      "fake-key",
      answers(["staged", "staged", "approved"]),
      pause,
    )
    == Ok(Nil)
  assert list.length(ets_get(pauses)) == 2
}

pub fn rejection_expiry_and_changes_end_the_wait_test() {
  let assert Error(rejected) =
    publish.wait(staged(), "fake-key", answers(["rejected"]), fn() { Nil })
  assert string.contains(rejected, "was rejected")
  let assert Error(expired) =
    publish.wait(staged(), "fake-key", answers(["staged", "expired"]), fn() {
      Nil
    })
  assert string.contains(expired, "was expired")
  let assert Error(changed) =
    publish.wait(
      staged(),
      "fake-key",
      fn(_, _) { Ok(#("approved", "different")) },
      fn() { Nil },
    )
  assert string.contains(changed, "changed while waiting")
  let assert Error(unknown) =
    publish.wait(
      publish.staging(approval),
      "fake-key",
      fn(_, _) { panic },
      fn() { Nil },
    )
  assert string.contains(unknown, approval)
}

fn package(dir: String) {
  support.write(
    dir <> "/pooka.toml",
    "name = \"app\"\nversion = \"0.1.0\"\ndescription = \"A useful library\"\nlicences = [\"MIT\"]\n",
  )
  support.write(dir <> "/src/value.pooka", "module value\nanswer() { 42 }")
  support.write(
    dir <> "/README.md",
    "# An actual package\nThis library returns an answer.\n",
  )
}

fn publish(dir: String, arguments: List(String), poll: publish.Poll) {
  publish_command.run_with_waiting(
    arguments,
    command.plain(dir),
    fn(_) { panic },
    fn() { "fake-key" },
    fn() { "" },
    fn(_, _, _, _) { Ok(publish.Staged(staged())) },
    session.Interaction(fn() { False }, fn(_) { panic }, fn(_) { panic }, fn(_) {
      Nil
    }),
    poll,
    fn() { Nil },
  )
}

pub fn a_staged_publish_shows_its_expiry_and_offers_to_wait_test() {
  use dir <- support.with_directory("publish_staged_expiry")
  package(dir)
  let outcome = publish(dir, ["--yes"], fn(_, _) { panic })
  assert outcome.status == 0
  assert string.contains(
    outcome.stdout,
    "Approve at " <> approval <> " (expires at 2026-12-28T10:00:00Z)",
  )
  assert string.contains(outcome.stdout, "Run with --wait")
}

pub fn waiting_reports_the_publication_once_approved_test() {
  use dir <- support.with_directory("publish_wait_approved")
  package(dir)
  let outcome =
    publish(dir, ["--yes", "--wait"], answers(["staged", "approved"]))
  assert outcome.status == 0
  assert string.starts_with(
    outcome.stdout,
    "\nApproved. Published app 0.1.0 and documentation to Hex.",
  )
}

pub fn a_rejected_wait_fails_test() {
  use dir <- support.with_directory("publish_wait_rejected")
  package(dir)
  let outcome = publish(dir, ["--yes", "--wait"], answers(["rejected"]))
  assert outcome.status == 1
  assert string.contains(outcome.stderr, "Nothing was published.")
}

type Table

@external(erlang, "publish_staging_test_ffi", "new")
fn ets_new() -> Table

@external(erlang, "publish_staging_test_ffi", "put")
fn ets_put(table: Table, value: List(String)) -> Nil

@external(erlang, "publish_staging_test_ffi", "get")
fn ets_get(table: Table) -> List(String)
