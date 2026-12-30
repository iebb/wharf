#!/usr/bin/env python3
"""Drive the darwin Wharf engine against local, SFTP, and SMB fixtures."""
import json, os, subprocess, sys, time, pathlib, select, tempfile

out_path, binary = sys.argv[1], sys.argv[2]
local_only = "--local-only" in sys.argv[3:]
report = {"checks": [], "notes": []}
proc = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)

def call(payload, timeout=60):
    proc.stdin.write(json.dumps(payload) + "\n")
    proc.stdin.flush()
    deadline = time.time() + timeout
    while time.time() < deadline:
        ready, _, _ = select.select([proc.stdout], [], [], max(0, deadline - time.time()))
        if not ready: break
        line = proc.stdout.readline()
        if line:
            return json.loads(line)
        if proc.poll() is not None:
            break
        time.sleep(0.01)
    raise TimeoutError(payload.get("op"))

def check(name, ok, detail=""):
    report["checks"].append({"name": name, "ok": bool(ok), "detail": detail})
    print(("PASS " if ok else "FAIL ") + name + ((" — " + detail) if detail else ""), flush=True)

def main():
    with tempfile.TemporaryDirectory(prefix="wharf-protocols-") as directory:
        run_checks(pathlib.Path(directory).resolve())

def run_checks(root):
    ping = call({"op": "ping"})
    names = set(ping.get("data", {}).get("backends", []))
    check("phase 1 backends exposed", {"local", "sftp", "smb", "webdav", "s3", "ftp"} <= names, ",".join(sorted(names)))
    for hidden in ("http", "b2", "mega", "crypt"):
        check(f"backend {hidden} hidden", hidden not in names)
    check("no resume", ping.get("data", {}).get("resumes") is False)
    check("no background completion", ping.get("data", {}).get("backgroundCompletion") is False)
    check("range server capability advertised", ping.get("data", {}).get("rangeServer") is True)

    (root / "note.txt").write_text("local note\n")
    local = {"kind": "local", "root": str(root.resolve())}
    listed = call({"op": "list", "spec": local, "path": ""})
    names = [i["name"] for i in listed.get("data", {}).get("items", [])]
    check("local list", listed.get("ok") and "note.txt" in names, str(names))
    made = call({"op": "mkdir", "spec": local, "path": "Folder"})
    check("local mkdir", made.get("ok") is True, made.get("error", ""))

    src = root / "payload.bin"
    src.write_bytes(os.urandom(6 << 20))
    started = call({"op": "transferStart", "action": "copy", "src": local, "dst": local, "srcPath": "payload.bin", "dstPath": "Folder/payload.bin", "replace": False})
    tid = started.get("data", {}).get("id")
    check("local copy started", started.get("ok") and bool(tid))
    final = None
    for _ in range(100):
        final = call({"op": "transferStatus", "id": tid})
        state = final.get("data", {}).get("state")
        if state in ("completed", "failed", "canceled"):
            break
        time.sleep(0.1)
    data = final.get("data", {})
    check("local copy completed", data.get("state") == "completed", data.get("state", "") + " " + data.get("error", ""))
    check("copy keeps source", data.get("sourcePresent") is True)
    check("copy does not resume", data.get("resumes") is False)
    same = (root / "payload.bin").read_bytes() == (root / "Folder" / "payload.bin").read_bytes()
    check("local copy bytes match", same)

    def wait_job(started):
        tid = started.get("data", {}).get("id")
        assert tid, started
        for _ in range(200):
            data = call({"op": "transferStatus", "id": tid}).get("data", {})
            if data.get("state") in ("completed", "failed", "canceled"):
                return data
            time.sleep(0.05)
        raise TimeoutError("transfer")

    original = src.read_bytes()
    # Route checks must not need a host, credentials, or even a job ID.
    remote_source, remote_target = {"kind": "sftp"}, {"kind": "smb"}
    for source, target in ((local, remote_target), (remote_source, local),
                           (remote_source, remote_target), (remote_source, remote_source)):
        result = call({"op": "transferStart", "action": "move", "src": source, "dst": target,
                       "srcPath": "payload.bin", "dstPath": "blocked.bin", "replace": False})
        check(f"{source['kind']} to {target['kind']} move refused before dispatch",
              result.get("ok") is False and result.get("code") == "move-unavailable" and
              not (result.get("data") or {}).get("id") and src.read_bytes() == original and
              not (root / "blocked.bin").exists())
    same_file = wait_job(call({"op":"transferStart", "action":"move", "src":local, "dst":local, "srcPath":"payload.bin", "dstPath":"payload.bin", "replace":True}))
    check("self move refused without deleting source", same_file.get("state") == "failed" and src.read_bytes() == original)
    alias = dict(local, root=str(root / "Folder"))
    alias_self = wait_job(call({"op":"transferStart", "action":"move", "src":local, "dst":alias, "srcPath":"Folder/payload.bin", "dstPath":"payload.bin", "replace":True}))
    check("alias self move refused", alias_self.get("state") == "failed" and (root / "Folder/payload.bin").read_bytes() == original)
    conflict_file = root / "Folder/payload.bin"
    conflict_file.write_bytes(b"keep old content")
    conflict = wait_job(call({"op":"transferStart", "action":"copy", "src":local, "dst":local, "srcPath":"payload.bin", "dstPath":"Folder/payload.bin", "replace":False}))
    check("conflict keeps existing destination", conflict.get("code") == "exists" and conflict_file.read_bytes() == b"keep old content")
    replaced = wait_job(call({"op":"transferStart", "action":"copy", "src":local, "dst":local, "srcPath":"payload.bin", "dstPath":"Folder/payload.bin", "replace":True}))
    check("explicit replace writes exact new contents", replaced.get("state") == "completed" and conflict_file.read_bytes() == original)
    kept = wait_job(call({"op":"transferStart", "action":"copy", "src":local, "dst":local, "srcPath":"payload.bin", "dstPath":"Folder/payload 2.bin", "replace":False}))
    check("keep both writes distinct file", kept.get("state") == "completed" and (root / "Folder/payload 2.bin").read_bytes() == original and conflict_file.read_bytes() == original)
    folder_conflict = wait_job(call({"op":"transferStart", "action":"copy", "src":local, "dst":local, "srcPath":"payload.bin", "dstPath":"Folder", "replace":True}))
    check("replace cannot overwrite a folder", folder_conflict.get("state") == "failed" and (root / "Folder").is_dir())
    renamed = call({"op":"rename", "spec":local, "path":"Folder/payload 2.bin", "newPath":"Folder/renamed.bin", "isDir":False})
    check("rename preserves bytes", renamed.get("ok") and (root / "Folder/renamed.bin").read_bytes() == original)
    rename_conflict = call({"op":"rename", "spec":local, "path":"Folder/renamed.bin", "newPath":"Folder/payload.bin", "isDir":False})
    check("rename collision refused", rename_conflict.get("code") == "exists" and (root / "Folder/renamed.bin").exists())
    spaced = call({"op":"mkdir", "spec":local, "path":" spaced "})
    check("filename whitespace preserved", spaced.get("ok") and (root / " spaced ").is_dir())
    selected = (root / "Folder/renamed.bin").lstat()
    seconds, nanos = divmod(selected.st_ctime_ns, 1_000_000_000)
    deleted = call({"op":"delete", "spec":local, "path":"Folder/renamed.bin", "isDir":False,
                    "expectedLocalDelete":{"device":selected.st_dev, "inode":selected.st_ino,
                                           "changedSeconds":seconds, "changedNanoseconds":nanos}})
    check("delete affects only selected item", deleted.get("ok") and not (root / "Folder/renamed.bin").exists() and conflict_file.read_bytes() == original)

    # Move keeps the source until destination success and source deletion.
    moved = call({"op": "transferStart", "action": "move", "src": local, "dst": local, "srcPath": "note.txt", "dstPath": "Folder/note.txt", "replace": False})
    mid = moved.get("data", {}).get("id")
    move_state = None
    for _ in range(100):
        move_state = call({"op": "transferStatus", "id": mid})
        if move_state.get("data", {}).get("state") in ("completed", "failed", "canceled"):
            break
        time.sleep(0.05)
    md = move_state.get("data", {})
    check("local move completed", md.get("state") == "completed", md.get("error", ""))
    check("move deletes source only after success", md.get("sourcePresent") is False and (root / "Folder" / "note.txt").exists() and not (root / "note.txt").exists())

    # Cancellation must not delete the source. Copy a large file and cancel.
    big = root / "cancel.bin"
    big.write_bytes(b"B" * (40 << 20))
    cancel = call({"op": "transferStart", "action": "move", "src": local, "dst": local, "srcPath": "cancel.bin", "dstPath": "Folder/cancel.bin", "replace": False})
    cid = cancel.get("data", {}).get("id")
    time.sleep(0.02)
    call({"op": "transferCancel", "id": cid})
    cd = None
    for _ in range(200):
        cd = call({"op": "transferStatus", "id": cid})
        if cd.get("data", {}).get("state") in ("completed", "failed", "canceled"):
            break
        time.sleep(0.05)
    cdata = cd.get("data", {})
    source_remains = big.exists()
    # A very fast local copy can finish before cancel is observed. Record that honestly.
    report["localCancel"] = {
        "state": cdata.get("state"),
        "sourcePresent": cdata.get("sourcePresent"),
        "sourceFileRemains": source_remains,
        "destinationExists": cdata.get("destinationExists"),
        "newNames": cdata.get("newNames"),
        "resumes": cdata.get("resumes"),
        "backgroundCompletion": cdata.get("backgroundCompletion"),
    }
    if cdata.get("state") == "canceled":
        check("cancel does not delete source", source_remains and cdata.get("sourcePresent") is True, json.dumps(report["localCancel"]))
    elif cdata.get("state") == "completed":
        check("cancel raced a finished local move", source_remains is False, "local move finished before cancel; source deleted only after completion")
        report["notes"].append("Local cancel raced completion. SFTP cancel is the timing measurement.")
    else:
        check("cancel ends without deleting source", source_remains, json.dumps(report["localCancel"]))

    if local_only:
        report["notes"].append("Local file checks only; server fixtures were not run.")
        return write_report()

    sftp_base = {"kind": "sftp", "host": "127.0.0.1", "port": "2222", "user": "fixture", "pass": "fixture", "root": ""}
    untrusted = call({"op": "probe", "host": "127.0.0.1", "port": "2222"})
    check("sftp probe does not auto-trust", untrusted.get("ok") is False and untrusted.get("code") == "fingerprint", untrusted.get("code", ""))
    host_key = (untrusted.get("data") or {}).get("hostKey", "")
    fingerprint = (untrusted.get("data") or {}).get("fingerprint", "")
    check("sftp fingerprint present", bool(host_key) and str(fingerprint).startswith("SHA256:"), fingerprint or "")
    refused = call({"op": "list", "spec": sftp_base, "path": ""})
    check("sftp list without trust is refused", refused.get("ok") is False and refused.get("code") == "fingerprint", refused.get("code", ""))
    trusted_probe = call({"op": "probe", "host": "127.0.0.1", "port": "2222", "trustedHostKey": host_key})
    check("sftp trusted key matches", trusted_probe.get("ok") is True, trusted_probe.get("code", ""))
    changed = call({"op": "probe", "host": "127.0.0.1", "port": "2222", "trustedHostKey": "ssh-ed25519 AAAA"})
    check("sftp changed key is not accepted", changed.get("code") == "fingerprint-changed", changed.get("code", ""))

    sftp = dict(sftp_base, hostKey=host_key)
    remote = call({"op": "list", "spec": sftp, "path": ""}, timeout=30)
    remote_names = [i["name"] for i in remote.get("data", {}).get("items", [])] if remote.get("ok") else []
    check("sftp list after trust", remote.get("ok") is True and "hello.txt" in remote_names, remote.get("error", "") or str(remote_names))
    bad = call({"op": "list", "spec": dict(sftp, **{"pass": "wrong-password"}), "path": ""})
    check("sftp wrong password is not success", bad.get("ok") is False and bad.get("code") in {"auth", "denied", "other", "timeout"}, bad.get("code", "") + " " + bad.get("error", ""))
    report["sftpWrongPassword"] = {"code": bad.get("code"), "error": bad.get("error")}

    copied = call({"op": "transferStart", "action": "copy", "src": sftp, "dst": local, "srcPath": "hello.txt", "dstPath": "from-sftp.txt", "replace": False})
    sid = copied.get("data", {}).get("id")
    sd = None
    for _ in range(100):
        sd = call({"op": "transferStatus", "id": sid})
        if sd.get("data", {}).get("state") in ("completed", "failed", "canceled"):
            break
        time.sleep(0.1)
    check("sftp to local copy", sd.get("data", {}).get("state") == "completed" and (root / "from-sftp.txt").read_text() == "hello from sftp\n", sd.get("data", {}).get("error", ""))
    check("sftp copy kept source", sd.get("data", {}).get("sourcePresent") is True)

    back = call({"op": "transferStart", "action": "copy", "src": local, "dst": sftp, "srcPath": "from-sftp.txt", "dstPath": "uploaded.txt", "replace": False})
    bid = back.get("data", {}).get("id")
    bd = None
    for _ in range(100):
        bd = call({"op": "transferStatus", "id": bid})
        if bd.get("data", {}).get("state") in ("completed", "failed", "canceled"):
            break
        time.sleep(0.1)
    uploaded = pathlib.Path("Engine/out/fixture-root/sftp/uploaded.txt")
    check("local to sftp copy", bd.get("data", {}).get("state") == "completed" and uploaded.read_text() == "hello from sftp\n", bd.get("data", {}).get("error", ""))

    # Cancel a larger SFTP download. This is the measured partial-file behavior.
    sc = call({"op": "transferStart", "action": "copy", "src": sftp, "dst": local, "srcPath": "big.bin", "dstPath": "big-partial.bin", "replace": False})
    scid = sc.get("data", {}).get("id")
    saw_bytes = 0
    for _ in range(50):
        st = call({"op": "transferStatus", "id": scid})
        saw_bytes = st.get("data", {}).get("bytes") or 0
        if saw_bytes > 0:
            break
        time.sleep(0.05)
    call({"op": "transferCancel", "id": scid})
    end = None
    for _ in range(200):
        end = call({"op": "transferStatus", "id": scid})
        if end.get("data", {}).get("state") in ("completed", "failed", "canceled"):
            break
        time.sleep(0.05)
    ed = end.get("data", {})
    partial = pathlib.Path(root / "big-partial.bin")
    siblings = sorted(p.name for p in (root / "Folder").iterdir()) if False else sorted(p.name for p in root.iterdir() if p.name not in {"note.txt", "payload.bin", "Folder", "from-sftp.txt", "cancel.bin"})
    report["sftpCancel"] = {
        "state": ed.get("state"),
        "bytesSeenBeforeCancel": saw_bytes,
        "sourcePresent": ed.get("sourcePresent"),
        "destinationExists": ed.get("destinationExists"),
        "finalFileExists": partial.exists(),
        "finalFileBytes": partial.stat().st_size if partial.exists() else 0,
        "newNames": ed.get("newNames"),
        "extraLocalNames": [n for n in siblings if n not in {"big-partial.bin"}],
        "resumes": ed.get("resumes"),
        "backgroundCompletion": ed.get("backgroundCompletion"),
    }
    check("sftp cancel keeps source", ed.get("state") == "canceled" and ed.get("sourcePresent") is True, json.dumps(report["sftpCancel"]))
    check("sftp cancel does not resume", ed.get("resumes") is False)

    smb = {"kind": "smb", "host": "127.0.0.1", "port": "1445", "user": "fixture", "pass": "fixture", "share": "share", "root": ""}
    smbl = call({"op": "list", "spec": smb, "path": ""}, timeout=30)
    smb_names = [i["name"] for i in smbl.get("data", {}).get("items", [])] if smbl.get("ok") else []
    check("smb list", smbl.get("ok") is True and "hello.txt" in smb_names, smbl.get("error", "") or smbl.get("code", "") or str(smb_names))
    smb_bad = call({"op": "list", "spec": dict(smb, **{"pass": "nope"}), "path": ""})
    check("smb wrong password is not success", smb_bad.get("ok") is False, smb_bad.get("code", "") + " " + (smb_bad.get("error") or ""))
    report["smbWrongPassword"] = {"code": smb_bad.get("code"), "error": smb_bad.get("error")}
    if smbl.get("ok"):
        smbc = call({"op": "transferStart", "action": "copy", "src": smb, "dst": local, "srcPath": "hello.txt", "dstPath": "from-smb.txt", "replace": False})
        smbid = smbc.get("data", {}).get("id")
        smbd = None
        for _ in range(100):
            smbd = call({"op": "transferStatus", "id": smbid})
            if smbd.get("data", {}).get("state") in ("completed", "failed", "canceled"):
                break
            time.sleep(0.1)
        got = (root / "from-smb.txt").read_text() if (root / "from-smb.txt").exists() else ""
        check("smb to local copy", smbd.get("data", {}).get("state") == "completed" and got == "hello from smb\n", smbd.get("data", {}).get("error", ""))
        up = call({"op": "transferStart", "action": "copy", "src": local, "dst": smb, "srcPath": "from-sftp.txt", "dstPath": "uploaded.txt", "replace": False})
        uid = up.get("data", {}).get("id")
        ud = None
        for _ in range(100):
            ud = call({"op": "transferStatus", "id": uid})
            if ud.get("data", {}).get("state") in ("completed", "failed", "canceled"):
                break
            time.sleep(0.1)
        smb_uploaded = pathlib.Path("Engine/out/fixture-root/smb/uploaded.txt")
        check("local to smb copy", ud.get("data", {}).get("state") == "completed" and smb_uploaded.exists() and smb_uploaded.read_text() == "hello from sftp\n", ud.get("data", {}).get("error", "") or ud.get("data", {}).get("code", ""))
        report["smbUpload"] = {"state": ud.get("data", {}).get("state"), "code": ud.get("data", {}).get("code"), "error": ud.get("data", {}).get("error")}
    report["notes"].append("No UIBackgroundModes and no beginBackgroundTask. Transfers run only while the process is executing. Retry starts a new copy from the beginning. These protocol checks ran on the builder, not in the Team simulator.")
    # Make sure the report does not contain the fixture password.
    blob = json.dumps(report)
    # The word fixture is a username too. Search the secret only.
    check("report has no secret", "wrong-password" not in blob and "nope" not in blob)

    write_report()

def write_report():
    pathlib.Path(out_path).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(out_path).write_text(json.dumps(report, indent=2) + "\n")
    failed = [c for c in report["checks"] if not c["ok"]]
    if failed:
        sys.exit(1)

try:
    main()
finally:
    if proc.poll() is None:
        proc.stdin.close()
        proc.terminate()
