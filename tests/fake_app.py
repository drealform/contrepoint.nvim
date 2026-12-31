#!/usr/bin/env python3
"""Plays the Contrepoint app against a headless Neovim running the plugin in WSL mode.

Usage: fake_app.py <discovery dir> <nvim server socket> <work dir>
Exits 0 when every check passes.
"""
import glob
import json
import os
import queue
import re
import socket
import subprocess
import sys
import threading
import time

DISCOVERY, NVIM_SOCK, WORK = sys.argv[1], sys.argv[2], sys.argv[3]
failures = []


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        failures.append(what)


def plugin_version():
    """The plugin's public version (init.lua): the hello carries the same one, set in host.lua."""
    init = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lua", "contrepoint", "init.lua")
    with open(init, encoding="utf-8") as f:
        return re.search(r'^M\.version = "([^"]+)"', f.read(), re.M).group(1)


def find_discovery(timeout=15):
    end = time.time() + timeout
    while time.time() < end:
        files = [f for f in glob.glob(os.path.join(DISCOVERY, "*.json"))]
        if files:
            with open(files[0], encoding="utf-8") as fh:
                return files[0], json.load(fh)
        time.sleep(0.05)
    raise SystemExit("no discovery file in " + DISCOVERY)


def connect(port, timeout=5):
    end = time.time() + timeout
    while True:
        try:
            return socket.create_connection(("127.0.0.1", port), timeout=2)
        except OSError:
            if time.time() > end:
                raise
            time.sleep(0.1)


class Conn:
    def __init__(self, sock):
        self.sock = sock
        self.sock.settimeout(None)
        self.responses = {}
        self.notes = queue.Queue()
        self.cv = threading.Condition()
        self.next_id = 1
        self.closed = False
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        buf = b""
        while True:
            try:
                chunk = self.sock.recv(65536)
            except OSError:
                chunk = b""
            if not chunk:
                with self.cv:
                    self.closed = True
                    self.cv.notify_all()
                return
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if not line.strip():
                    continue
                msg = json.loads(line.decode("utf-8"))
                if "method" in msg:
                    self.notes.put(msg)
                else:
                    with self.cv:
                        self.responses[msg["id"]] = msg
                        self.cv.notify_all()

    def send(self, obj):
        self.sock.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))

    def notify(self, method, params=None):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)

    def request(self, method, params=None, timeout=10):
        rid = self.next_id
        self.next_id += 1
        msg = {"jsonrpc": "2.0", "id": rid, "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)
        with self.cv:
            ok = self.cv.wait_for(lambda: rid in self.responses or self.closed, timeout)
            if not ok or rid not in self.responses:
                raise RuntimeError(f"no answer to {method}")
            return self.responses.pop(rid)

    def result(self, method, params=None):
        resp = self.request(method, params)
        if "error" in resp:
            raise RuntimeError(f"{method}: {resp['error']}")
        return resp["result"]

    def wait_note(self, method, timeout=5, pred=lambda p: True):
        end = time.time() + timeout
        while time.time() < end:
            try:
                msg = self.notes.get(timeout=max(end - time.time(), 0.01))
            except queue.Empty:
                break
            if msg["method"] == method and pred(msg.get("params")):
                return msg.get("params")
        return None


def utf16_offset_to_index(line, units):
    """Python index of a UTF-16 column in a line."""
    count = 0
    for i, ch in enumerate(line):
        if count >= units:
            return i
        count += 2 if ord(ch) > 0xFFFF else 1
    return len(line)


def apply_edit(text, edit):
    lines = text.split("\n")

    def offset(pos):
        o = sum(len(lines[i]) + 1 for i in range(pos["line"]))
        line = lines[pos["line"]] if pos["line"] < len(lines) else ""
        return o + utf16_offset_to_index(line, pos["character"])

    s, e = offset(edit["range"]["start"]), offset(edit["range"]["end"])
    return text[:s] + edit["text"] + text[e:]


def nvim_keys(keys):
    subprocess.run(["nvim", "--server", NVIM_SOCK, "--remote-send", keys], check=True)


def main():
    disco_path, info = find_discovery()
    check(not disco_path.endswith(".tmp"), "discovery file is the renamed one")
    check(isinstance(info.get("port"), int) and info["port"] > 0, "discovery has a port")
    check(len(info.get("token", "")) >= 32, "discovery token has at least 128 bits")
    check(info.get("protocolVersion") == 1 and isinstance(info.get("pid"), int) and "distro" in info,
          "discovery has protocolVersion, pid and distro")

    # A wrong token: the plugin closes the connection.
    bad = connect(info["port"])
    bad.sendall(b'{"jsonrpc":"2.0","method":"editor/auth","params":{"token":"00"}}\n')
    bad.sendall(b'{"jsonrpc":"2.0","id":1,"method":"editor/getWorkspace"}\n')
    bad.settimeout(5)
    try:
        data = bad.recv(4096)
    except (socket.timeout, ConnectionResetError):
        data = None
    check(data == b"", "wrong token: connection closed without an answer")
    bad.close()

    # A request before the token: closed too.
    bad2 = connect(info["port"])
    bad2.sendall(b'{"jsonrpc":"2.0","id":1,"method":"editor/hello","params":{}}\n')
    bad2.settimeout(5)
    try:
        data = bad2.recv(4096)
    except (socket.timeout, ConnectionResetError):
        data = None
    check(data == b"", "no token first: connection closed")
    bad2.close()

    conn = Conn(connect(info["port"]))
    conn.notify("editor/auth", {"token": info["token"]})
    hello = conn.result("editor/hello", {"appVersion": "1.0.2", "protocolVersion": 1, "appPid": 4242})
    check(hello["hostKind"] == "neovim" and hello["hostName"] == "Neovim", "hello: host kind and name")
    check(hello["protocolVersion"] == 1 and hello["pluginVersion"] == plugin_version(), "hello: versions")
    check(hello["reason"] == "startup", "hello: reason startup (auto-connect)")
    check(hello["reveal"] is True, "hello: reveal")
    # Offered only by a Neovim that has :lsp restart (0.12+).
    check(isinstance(hello["capabilities"].pop("restartLanguageServer", None), bool), "hello: restartLanguageServer")
    check(hello["capabilities"] == {"decorations": True, "diffView": True, "reliableSaveSignal": True,
                                     "problemsPush": True, "diagnosticsForUnopenedFiles": False,
                                     "windowReload": False, "clipboardPaste": True, "choose": True,
                                     "openFolder": True, "closeDocument": True}, "hello: capabilities")
    ws = hello["workspace"]
    check(len(ws["roots"]) == 1 and ws["roots"][0].startswith("/") and ws["name"], "hello: one workspace root")
    check(hello["titleMarker"] == f"[Contrepoint:{ws['name']}]", "hello: title marker")
    check(isinstance(hello["pid"], int) and hello["hostVersion"].count(".") == 2, "hello: pid and host version")

    path = os.path.join(WORK, "hello.txt")
    with open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write("héllo 😀 one\nline two\n")

    check(conn.result("editor/getOpenDocument", {"filePath": path}) is None, "getOpenDocument: null before opening")
    doc = conn.result("editor/showDocument", {"filePath": path})
    check(doc["filePath"] == path and doc["text"] == "héllo 😀 one\nline two\n", "showDocument: path and text")
    check(doc["isDirty"] is False and doc["languageId"] == "plaintext", "showDocument: clean, plaintext")
    act = conn.wait_note("editor/activeDocumentChanged", pred=lambda p: p["filePath"] == path)
    check(act is not None, "activeDocumentChanged after showDocument")
    check(conn.result("editor/isOpen", {"filePath": path}) is True, "isOpen")
    v0 = doc["version"]

    got = conn.result("editor/getOpenDocument", {"filePath": path})
    check(got["version"] == v0 and got["text"] == doc["text"], "getOpenDocument: same version and text")

    # applyEdit at the right version, then a stale one.
    rng = {"start": {"line": 0, "character": 9}, "end": {"line": 0, "character": 12}}  # "one", after the emoji
    v1 = conn.result("editor/applyEdit", {"filePath": path, "range": rng, "text": "ONE", "expectedVersion": v0})
    check(isinstance(v1, int) and v1 > v0, "applyEdit: new version")
    stale = conn.result("editor/applyEdit", {"filePath": path, "range": rng, "text": "XXX", "expectedVersion": v0})
    check(stale is None, "applyEdit: stale version answers null")
    got = conn.result("editor/getOpenDocument", {"filePath": path})
    check(got["text"] == "héllo 😀 ONE\nline two\n" and got["version"] == v1 and got["isDirty"] is True,
          "getOpenDocument after the edit")
    check(conn.result("editor/getDirtyFiles") == [path], "getDirtyFiles lists the edited file")

    active = conn.result("editor/getActiveEditor")
    check(active["document"]["filePath"] == path and active["lineCount"] == 3, "getActiveEditor: document, line count")

    # Watch the file, then type in Neovim.
    check(conn.result("editor/watchDocuments", {"filePaths": [path]}) is None, "watchDocuments")
    before = got["text"]
    nvim_keys("<Esc>2GA typed<Esc>")
    change = conn.wait_note("editor/documentChanged", pred=lambda p: p["filePath"] == path)
    check(change is not None and change.get("edits"), "documentChanged with edits for a watched file")
    if change:
        after = before
        for e in change["edits"]:
            after = apply_edit(after, e)
        check(after == change["text"] == "héllo 😀 ONE\nline two typed\n", "edit ranges are in the text before")
        check(change["version"] > v1, "documentChanged version grew")
        doc_now = conn.result("editor/getOpenDocument", {"filePath": path})
        check(doc_now["version"] == change["version"], "the last change carries the buffer's version")
        v2 = change["version"]
    else:
        v2 = conn.result("editor/getOpenDocument", {"filePath": path})["version"]

    # Save at a moved-on version fails; at the current one it works.
    check(conn.result("editor/saveDocument", {"filePath": path, "expectedVersion": v1}) is False,
          "saveDocument: false at an old version")
    check(conn.result("editor/saveDocument", {"filePath": path, "expectedVersion": v2}) is True,
          "saveDocument: true at the current version")
    saved = conn.wait_note("editor/documentSaved", pred=lambda p: p["filePath"] == path)
    check(saved is not None and saved["text"] == "héllo 😀 ONE\nline two typed\n", "documentSaved with text")
    with open(path, encoding="utf-8", newline="") as fh:
        check(fh.read() == "héllo 😀 ONE\nline two typed\n", "the file on disk")
    check(conn.result("editor/getDirtyFiles") == [], "getDirtyFiles empty after the save")

    # No language server or linter serves the file: its diagnostics say so, and the app need not wait for any.
    check(conn.result("editor/getFileDiagnostics", {"filePath": path}) == {"diagnostics": [], "noSource": True},
          "getFileDiagnostics: noSource for a plain buffer")

    # Errors.
    resp = conn.request("editor/noSuchMethod")
    check(resp.get("error", {}).get("code") == -32601, "unknown method: -32601")
    resp = conn.request("editor/applyEdit", {"filePath": path})
    check(resp.get("error", {}).get("code") == -32602, "bad params: -32602")

    # A second authenticated connection replaces the first.
    conn2 = Conn(connect(info["port"]))
    conn2.notify("editor/auth", {"token": info["token"]})
    hello2 = conn2.result("editor/hello", {"appVersion": "1.0.2", "protocolVersion": 1, "appPid": 4243})
    check(hello2["hostKind"] == "neovim", "a second connection gets its own hello")
    with conn.cv:
        conn.cv.wait_for(lambda: conn.closed, 5)
    check(conn.closed, "the older connection was closed")

    # Neovim exits: the discovery file goes away.
    try:
        nvim_keys("<Esc>:qa!<CR>")
    except subprocess.CalledProcessError:
        pass
    end = time.time() + 5
    while time.time() < end and os.path.exists(disco_path):
        time.sleep(0.05)
    check(not os.path.exists(disco_path), "discovery file removed when Neovim exits")

    print(f"\n{'all checks passed' if not failures else str(len(failures)) + ' failed'}", flush=True)
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
