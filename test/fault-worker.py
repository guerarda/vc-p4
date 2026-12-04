#!/usr/bin/env python3
"""Deterministic slow/failing P4 and diff substitute for responsiveness tests."""
import json
import os
import subprocess
import sys
import time

mode = os.environ.get("VC_P4_FAULT_MODE", "normal")
time.sleep(float(os.environ.get("VC_P4_FAULT_DELAY", "0")))
if mode == "hang":
    time.sleep(60)
if mode in {"auth", "outage"}:
    print("Login expired" if mode == "auth" else "TCP connect failed", file=sys.stderr)
    sys.exit(1)
args = [arg for arg in sys.argv[1:] if arg not in {"-Mj", "-ztag"}]
if args and args[0] in {"edit", "add", "revert", "delete", "sync"}:
    print(json.dumps({"action": args[0], "clientFile": args[-1]}))
elif args and args[0] in {"fstat", "where", "info", "client", "print", "filelog", "annotate"}:
    command = args[0]
    if command == "print" and "-o" in args:
        with open(args[args.index("-o") + 1], "wb") as out:
            out.write(b"one\ntwo\nthree\n")
    elif command == "print":
        sys.stdout.buffer.write(b"one\ntwo\nthree\n")
    elif command == "annotate":
        print(json.dumps({"depotFile": "//test/file", "rev": "1", "type": "text"}))
        for line in ("one\n", "two\n", "three\n"):
            print(json.dumps({"depotFile0": "//test/file", "lower0": "1", "lower": "17",
                              "upper": "17", "user": "alice", "data": line}))
    else:
        record = {
            "fstat": {"clientFile": args[-1], "depotFile": "//test/file", "haveRev": "1", "headRev": "1"},
            "where": {"path": args[-1]},
            "info": {"clientRoot": os.getcwd()},
            "client": {"Options": "allwrite"},
            "filelog": {"depotFile": "//test/file", "rev0": "1", "change0": "17",
                        "action0": "add", "user0": "alice", "time0": "1700000000",
                        "desc0": "fixture history"},
        }[command]
        if command == "fstat" and os.environ.get("VC_P4_FAULT_ACTION"):
            record["action"] = os.environ["VC_P4_FAULT_ACTION"]
        print(json.dumps(record))
else:
    if mode == "dos-diff":
        # Simulate Windows text-mode stdout, independently of input file bytes.
        result = subprocess.run(["diff", *sys.argv[1:]], stdout=subprocess.PIPE)
        sys.stdout.buffer.write(result.stdout.replace(b"\n", b"\r\n"))
        sys.exit(result.returncode)
    os.execvp("diff", ["diff", *sys.argv[1:]])
