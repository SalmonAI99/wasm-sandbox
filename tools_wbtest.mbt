///|
async test "workspace tools reject escaping paths and ambiguous edits" {
  let workspace = @fs.tmpdir(prefix="nano-moon-tools")
  defer @fs.remove(workspace, recursive=true)
  let root = workspace + "/project"
  @fs.mkdir(root)
  let outside = workspace + "/outside.txt"
  let missing = workspace + "/missing.txt"
  @fs.write_text(outside, "private")
  @fs.symlink(root + "/escape.txt", target=outside)
  @fs.symlink(root + "/dangling.txt", target=missing)
  @fs.write_text(root + "/.ignore", "ignored.txt\n")
  @fs.write_text(root + "/ignored.txt", "needle\n")
  write_project_file(root, "note.txt", "needle\nneedle\n")
  assert_true(
    (Some(regular_file(root, "../outside.txt")) catch { _ => None }) is None,
  )
  assert_true(
    (Some(regular_file(root, "escape.txt")) catch { _ => None }) is None,
  )
  assert_true(
    (Some(write_project_file(root, "dangling.txt", "fail")) catch { _ => None })
    is None,
  )
  assert_false(@fs.exists(missing))
  assert_eq(@fs.read_text(outside), "private")
  let args : Map[String, Json] = {
    "path": "note.txt",
    "old": "needle",
    "new": "found",
  }
  assert_true((Some(run_tool(root, "edit", args)) catch { _ => None }) is None)
  assert_eq(@fs.read_text(root + "/note.txt"), "needle\nneedle\n")
  assert_true(search(root, ".", "*.txt", true).contains("note.txt"))
  let matches = search(root, ".", "needle", false)
  assert_true(matches.contains("note.txt:1:needle"))
  assert_false(matches.contains("ignored.txt"))
  args["all"] = true
  assert_eq(run_tool(root, "edit", args), "ok")
  assert_eq(@fs.read_text(root + "/note.txt"), "found\nfound\n")
}

///|
async test "shell captures both streams, strips the provider key, and keeps the exit status" {
  let command =
    #|test -z "${OPENAI_API_KEY+x}" || exit 99
    #|printf stdout
    #|printf stderr >&2
    #|exit 7
  let args : Map[String, Json] = { "cmd": Json::string(command) }
  assert_eq(run_tool(".", "bash", args), "Exit status 7\nstdoutstderr")
  let (status, output, truncated) = capture(
    ".",
    "bash",
    ["-c", "printf 0123456789"],
    5,
    2000,
  )
  assert_eq(status, Some(0))
  assert_eq(output, "01234")
  assert_true(truncated)
}

///|
async test "timeout terminates commands with children holding open the output pipe" {
  let root = @fs.tmpdir(prefix="nano-moon-timeout")
  defer @fs.remove(root, recursive=true)
  let (status, _, _) = capture(
    root,
    "timeout",
    [
      "--kill-after=0.1s", "0.1s", "bash", "-c", "(sleep 1; touch leaked) & wait",
    ],
    16384,
    3000,
  )
  assert_eq(status, Some(124))
  @async.sleep(1100)
  assert_false(@fs.exists(root + "/leaked"))
}
