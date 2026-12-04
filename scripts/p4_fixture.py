#!/usr/bin/env python3
"""Run a disposable two-workspace P4 fixture and Emacs integration tests.

Requires p4 and p4d; never connects to an existing server. Server launch flags:
https://help.perforce.com/helix-core/server-apps/p4sag/current/Content/P4SAG/appendix.p4d.html
"""
import argparse
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time

REPO = Path(__file__).resolve().parent.parent


def executable(value):
    found = shutil.which(value)
    if not found:
        raise ValueError(f"Missing executable: {value}. Supply --p4/--p4d/--emacs paths.")
    return str(Path(found).resolve())


def run_fixture(args):
    p4, p4d, emacs = map(executable, (args.p4, args.p4d, args.emacs))
    with tempfile.TemporaryDirectory(prefix="vc-p4-fixture-") as temp:
        root = Path(temp)
        server = root / "server"
        server.mkdir()
        # Select a loopback port. Fail on a startup race rather than attaching
        # to an existing service; readiness also verifies serverRoot below.
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = f"127.0.0.1:{sock.getsockname()[1]}"
        env = {k: v for k, v in os.environ.items() if not k.upper().startswith("P4")}
        env.update(P4PORT=port, P4USER="alice", P4CLIENT="alice-client",
                   P4CONFIG=".vc-p4-test-config", P4ENVIRO=str(root / "enviro"),
                   P4TICKETS=str(root / "tickets"), P4TRUST=str(root / "trust"))

        def p4run(*cmd, user="alice", text=None):
            return subprocess.run(
                [p4, "-p", port, "-u", user, "-c", f"{user}-client", *cmd],
                input=text, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                cwd=root, env=env, check=True, timeout=10).stdout

        with (root / "server-output").open("w") as output:
            process = subprocess.Popen(
                [p4d, "-C1" if args.case_handling == "insensitive" else "-C0", "-r", str(server), "-p", port, "-L", str(root / "server.log"),
                 "-J", str(root / "journal")], cwd=root, env=env,
                stdout=output, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic() + 10
                while True:
                    if process.poll() is not None:
                        raise RuntimeError("Fixture server exited during startup")
                    try:
                        info = p4run("-ztag", "info")
                        if f"... serverRoot {server}" not in info:
                            raise RuntimeError("Refusing unexpected server root")
                        break
                    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                        if time.monotonic() >= deadline:
                            raise RuntimeError("Fixture server did not become ready")
                        time.sleep(0.1)
                for user in ("alice", "bob"):
                    workspace = root / user
                    workspace.mkdir()
                    p4run("user", "-i", user=user, text=(
                        f"User: {user}\nEmail: {user}@example.invalid\nFullName: {user}\n"))
                    p4run("client", "-i", user=user, text=(
                        f"Client: {user}-client\nOwner: {user}\nRoot: {workspace}\n"
                        f"Options: {'noallwrite' if user == 'alice' else 'allwrite'} noclobber nocompress unlocked nomodtime normdir\n"
                        "LineEnd: local\nView:\n"
                        f"\t//depot/... //{user}-client/...\n"
                        f"\t-//depot/excluded/... //{user}-client/excluded/...\n"))
                alice_file = root / "alice" / "sample.txt"
                alice_file.write_text("one\ntwo\nthree\n", encoding="utf-8")
                initial_files = {
                    "clean.txt": b"unchanged\n",
                    "exclusive.txt": b"exclusive\n",
                    "ops-edit.txt": b"edit lifecycle\n",
                    "ops-lock.txt": b"exclusive lifecycle\n",
                    "ops-revert.txt": b"revert lifecycle\n",
                    "ops-auto-revert.txt": b"auto-revert lifecycle\n",
                    "ops-delete.txt": b"delete lifecycle\n",
                    "ops-move.txt": b"move lifecycle\n",
                    "ops-move-fail.txt": b"keep on failure\n",
                    "ops-move-target.txt": b"existing depot target\n",
                    "conflict.txt": b"original\n",
                    "stale.txt": b"original\n",
                    "café.txt": b"unicode path\n",
                    "gutter.txt": b"one\ntwo\nthree\n",
                    "history-source.txt": b"history one\nshared original\n",
                    "opened.txt": b"unchanged\n",
                    "unopened.txt": b"original\n",
                    "missing.txt": b"missing later\n",
                    "deleted.txt": b"deleted later\n",
                    "moved.txt": b"moved later\n",
                    "space name.txt": b"spaces\n",
                    "special#@%.txt": b"special\n",
                    "utf16.txt": "hello\nworld\n".encode("utf-16"),
                    "unicode.txt": "café\nλ\n".encode(),
                    "crlf.txt": b"one\r\ntwo\r\n",
                    "no-newline.txt": b"last line",
                    "binary.dat": bytes(range(256)),
                }
                for name, contents in initial_files.items():
                    path = root / "alice" / name
                    path.write_bytes(contents)
                    p4run("add", "-f", str(path))
                p4run("add", str(alice_file))
                p4run("reopen", "-t", "text+l", str(root / "alice" / "exclusive.txt"))
                p4run("reopen", "-t", "text+l", str(root / "alice" / "ops-lock.txt"))
                p4run("submit", "-d", "fixture: initial contents")
                # Submitted move/integration ancestry, independent of lifecycle files.
                history_source = root / "alice" / "history-source.txt"
                p4run("sync", "//depot/history-source.txt", user="bob")
                bob_history = root / "bob" / "history-source.txt"
                p4run("edit", str(bob_history), user="bob")
                bob_history.write_bytes(b"history two\nshared original\n")
                p4run("submit", "-d", "fixture: history second revision\n\nfull description", user="bob")
                p4run("sync", str(history_source))
                history_branch = root / "alice" / "history-branch.txt"
                p4run("integrate", str(history_source), str(history_branch))
                p4run("submit", "-d", "fixture: branch history")
                p4run("edit", str(history_branch))
                history_branch.write_bytes(b"branch edit\nshared original\n")
                history_moved = root / "alice" / "history-moved.txt"
                p4run("move", str(history_branch), str(history_moved))
                p4run("submit", "-d", "fixture: move edited history")
                p4run("sync", "//depot/...", user="bob")
                bob_file = root / "bob" / "sample.txt"
                p4run("edit", str(bob_file), user="bob")
                bob_file.write_text("one\nnew depot line\nthree\n", encoding="utf-8")
                for name in ("conflict.txt", "stale.txt"):
                    path = root / "bob" / name
                    p4run("edit", str(path), user="bob")
                    path.write_text("depot edit\n")
                p4run("submit", "-d", "fixture: advance depot head", user="bob")
                conflict = root / "alice" / "conflict.txt"
                p4run("edit", str(conflict))
                conflict.write_text("local conflict\n")
                p4run("sync", str(conflict))
                p4run("edit", str(alice_file))
                alice_file.write_text("one\nlocal edit\nthree\n", encoding="utf-8")
                # Local lifecycle states, with no submission of these changes.
                p4run("edit", str(root / "alice" / "opened.txt"))
                unopened = root / "alice" / "unopened.txt"
                unopened.chmod(0o644)
                unopened.write_text("unopened edit\n")
                (root / "alice" / "missing.txt").unlink()
                p4run("delete", str(root / "alice" / "deleted.txt"))
                p4run("edit", str(root / "alice" / "moved.txt"))
                p4run("move", str(root / "alice" / "moved.txt"),
                      str(root / "alice" / "renamed.txt"))
                (root / "alice" / "added.txt").write_text("new file\n")
                p4run("add", str(root / "alice" / "added.txt"))
                test_env = dict(env, VC_P4_TEST_FILE=str(alice_file), VC_P4_PROGRAM=p4,
                                VC_P4_TEST_ROOT=str(root / "alice"),
                                VC_P4_TEST_CASE=args.case_handling)
                extra_args = (["-L", str(Path(args.diff_hl_dir).resolve()),
                               "-l", "vc-p4-gutter-integration-tests"]
                              if args.diff_hl_dir else [])
                subprocess.run(
                    [emacs, "-Q", "--batch", "--eval", "(setq load-prefer-newer t)", "-L", str(REPO), "-L", str(REPO / "test"),
                     "-l", "vc-p4-integration-tests", "-l", "vc-p4-history-integration-tests", "-l", "vc-p4-annotate-integration-tests", "-l", "vc-p4-compare-integration-tests", "-l", "vc-p4-dir-integration-tests", *extra_args, "-f", "ert-run-tests-batch-and-exit"],
                    cwd=root, env=test_env, check=True, timeout=60)
            finally:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                if (root / "server.log").exists() and process.returncode not in (0, -15):
                    print((root / "server.log").read_text(errors="replace")[-4000:])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--p4", default="p4")
    parser.add_argument("--p4d", default="p4d")
    parser.add_argument("--emacs", default="emacs")
    parser.add_argument("--diff-hl-dir", help="Load real gutter integration tests from this diff-hl checkout")
    parser.add_argument("--case-handling", choices=("insensitive", "sensitive"), default="insensitive")
    args = parser.parse_args()
    try:
        run_fixture(args)
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        parser.exit(1, f"P4 integration failed: {error}\n")


if __name__ == "__main__":
    main()
