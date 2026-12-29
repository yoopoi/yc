"""Smoke-test a running SyncDesk client using the shipped stdio MCP executable.

python tool/test_mcp.py            # read-only, never prints returned data
python tool/test_mcp.py --fixture  # only with the isolated pc-qa-032 APPDATA
"""

import argparse
import asyncio
import json
import os
from pathlib import Path
import secrets
import stat
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "dist" / "SyncDesk" / "SyncDeskMcp.exe"
QA = ROOT / ".tmp" / "pc-qa-032"
VERSION = "2025-06-18"
TOOLS = {
    "get_status": ([], []),
    "list_devices": ([], []),
    "list_chats": ([], []),
    "read_messages": (["device"], ["limit", "before"]),
    "send_text": (["devices", "text"], []),
    "send_files": (["devices", "paths"], []),
    "list_transfers": ([], ["device", "limit"]),
}


class CheckFailed(Exception):
    pass


def check(condition, label):
    # Labels must be static or originate from this script, never the peer.
    if not condition:
        raise CheckFailed(label)


def fixture_guard():
    # Deliberately don't set APPDATA here. The caller must start the isolated
    # client and this probe with the same explicit, pre-existing QA profile.
    check(Path(os.environ.get("APPDATA", "")) == QA, "fixture APPDATA mismatch")
    profile = QA / "SyncDesk"
    chats = profile / "Chats"
    label = "fixture profile missing or redirected"
    for directory in (QA.parent, QA, QA / "Share", profile, profile / "Mcp",
                      chats, chats / "Files"):
        entry = directory.lstat()
        check(stat.S_ISDIR(entry.st_mode) and
              not entry.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT, label)
    descriptor = profile / "Mcp" / "settings.dpapi"
    for file in (profile / "settings.dpapi", descriptor, chats / "messages.sqlite"):
        entry = file.lstat()
        check(stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1 and
              not entry.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT, label)
    # The stdio process reopens this descriptor on every call. A restarted
    # host publishes a new one, so require the original throughout the run.
    entry = descriptor.lstat()
    return entry.st_ino, entry.st_size, entry.st_mtime_ns


class Client:
    def __init__(self, child):
        self.child = child
        self.serial = 0
        self.stage = "initialize"

    async def write(self, packet):
        data = json.dumps({"jsonrpc": "2.0", **packet}, ensure_ascii=False)
        self.child.stdin.write(data.encode("utf-8") + b"\n")
        await self.child.stdin.drain()

    async def request(self, method, params, *, reject=False):
        self.stage = params["name"] if method == "tools/call" else method
        self.serial += 1
        await self.write({"method": method, "id": self.serial, "params": params})
        while True:
            line = await self.child.stdout.readline()
            check(line, self.stage + " unexpected EOF")
            reply = json.loads(line.decode("utf-8"))
            check(reply.get("jsonrpc") == "2.0", self.stage + " JSON-RPC")
            if "id" not in reply and "method" in reply:
                continue  # Server notification.
            check(reply.get("id") == self.serial, self.stage + " request ID")
            if "error" in reply:
                check(reject and reply["error"].get("code") in (-32601, -32602),
                      self.stage + " RPC error")
                return None
            result = reply.get("result")
            check(isinstance(result, dict), self.stage + " result")
            check(result.get("isError", False) is reject, self.stage + " error flag")
            return result

    async def start(self):
        info = await self.request("initialize", {
            "protocolVersion": VERSION,
            "capabilities": {},
            "clientInfo": {"name": "syncdesk-smoke", "version": "1.0"},
        })
        check(info.get("protocolVersion") == VERSION and
              "tools" in info["capabilities"] and info["serverInfo"]["name"],
              "initialize capabilities")
        await self.write({"method": "notifications/initialized"})
        result = await self.request("tools/list", {})
        schemas = {t["name"]: t["inputSchema"] for t in result["tools"]}
        for name, (required, optional) in TOOLS.items():
            schema = schemas.get("syncdesk_" + name, {})
            check(schema.get("type") == "object" and
                  set(schema.get("required", [])) == set(required) and
                  set(required + optional) <= schema.get("properties", {}).keys(),
                  "tools/list schema for " + name)

    async def tool(self, name, *, reject=False, **args):
        result = await self.request("tools/call", {
            "name": "syncdesk_" + name, "arguments": args,
        }, reject=reject)
        if reject:
            return
        payload = result.get("structuredContent")
        text = result["content"][0]
        check(isinstance(payload, dict) and text["type"] == "text" and
              json.loads(text["text"]) == payload, name + " content mismatch")
        return payload


def fields(row, **expected):
    for key, kind in expected.items():
        check(type(row.get(key)) is kind, "invalid field " + key)


def validate_message(row):
    fields(row, id=str, at=int, mine=bool, kind=str, state=str, read=bool)
    if row["kind"] == "text":
        fields(row, text=str)
    else:
        check(row["kind"] == "file", "message kind")
        fields(row, name=str, size=int)


async def history(client, **page):
    result = await client.tool("read_messages", device="local", limit=1, **page)
    fields(result, device=str, messages=list, hasMore=bool)
    check(result["device"] == "local" and len(result["messages"]) <= 1,
          "read_messages local scope or limit")
    for row in result["messages"]:
        validate_message(row)
    if result["hasMore"]:
        fields(result, nextBefore=str)
        check(result["nextBefore"] == result["messages"][0]["id"], "pagination cursor")
    else:
        check(result["nextBefore"] is None, "unexpected pagination cursor")
    return result


async def inspect(client, fixture):
    status = await client.tool("get_status")
    fields(status, name=str, platform=str, onlineCount=int, network=str)
    check(status["platform"] == "Windows" and
          status["network"] in ("online", "offline", "paused"), "status")
    if fixture:
        check(status["name"] == "SyncDesk QA 032", "not the QA client")
    devices = await client.tool("list_devices")
    fields(devices, devices=list)
    for device in devices["devices"]:
        fields(device, id=str, name=str, platform=str, online=bool)
    ids = {row["id"] for row in devices["devices"]}
    check("local" in ids, "no local device")
    chats = await client.tool("list_chats")
    fields(chats, chats=list)
    for chat in chats["chats"]:
        fields(chat, device=str, name=str, platform=str, online=bool, unread=int)
        if chat["latest"] is not None:
            validate_message(chat["latest"])
    await history(client)
    jobs = await client.tool("list_transfers", limit=3)
    fields(jobs, transfers=list)
    check(len(jobs["transfers"]) <= 3, "transfer limit")
    for job in jobs["transfers"]:
        fields(job, id=str, device=str, name=str, state=str, size=int,
               done=int, total=int, outgoing=bool)
        check(type(job.get("speed")) in (int, float), "transfer speed")
    return ids


async def fixture_test(client, devices, descriptor):
    await client.tool("unsupported_probe", reject=True)
    unpaired = secrets.token_hex(32)
    check(unpaired not in devices, "unexpected test device collision")
    await client.tool("read_messages", device=unpaired, limit=1, reject=True)

    async def send(name, **args):
        check(fixture_guard() == descriptor, "QA client changed")
        result = await client.tool(name, devices=["local"], **args)
        fields(result, count=int, results=list)
        check(result["count"] == len(result["results"]) == 1, name + " count")
        row = result["results"][0]
        fields(row, device=str, id=str, state=str)
        check(row["device"] == "local" and row["state"] != "error", name + " delivery")
        return row["id"]

    marker = secrets.token_hex(8)
    text = "中文同步测试 📱\n" + marker
    text_id = await send("send_text", text=text)
    data = ("文件内容回读\n" + marker).encode("utf-8")
    # Keep the source out of both the shared tree and the private profile.
    with tempfile.TemporaryDirectory(dir=QA) as folder:
        sample = Path(folder) / ("测试附件-" + marker + ".txt")
        sample.write_bytes(data)
        file_id = await send("send_files", paths=[str(sample)])

    latest = await history(client)
    item = latest["messages"][0]
    check(item["id"] == file_id and item["mine"] and item["kind"] == "file" and
          item["name"] == sample.name and item["size"] == len(data) and
          item["state"] == "complete" and latest["hasMore"], "file readback")
    previous = await history(client, before=latest["nextBefore"])
    item = previous["messages"][0]
    check(item["id"] == text_id and item["mine"] and item["kind"] == "text" and
          item["text"] == text and item["state"] == "sent", "text readback")


async def run(fixture):
    descriptor = fixture_guard() if fixture else None
    check(EXE.is_file(), "build dist/SyncDesk/SyncDeskMcp.exe first")
    child = await asyncio.create_subprocess_exec(
        str(EXE), "--stdio", cwd=EXE.parent, limit=8 * 1024 * 1024,
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    client = Client(child)
    try:
        await asyncio.wait_for(client.start(), 15)
        devices = await asyncio.wait_for(inspect(client, fixture), 30)
        if fixture:
            await asyncio.wait_for(fixture_test(client, devices, descriptor), 45)
    except CheckFailed:
        raise
    except Exception as error:
        raise CheckFailed(client.stage + " " + type(error).__name__) from None
    finally:
        child.stdin.close()
        try:
            await asyncio.wait_for(child.wait(), 3)
        except asyncio.TimeoutError:
            child.kill()
            await child.wait()
    check(child.returncode == 0, "stdio shutdown")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--fixture", action="store_true",
                        help="test isolated QA local sends and readback")
    try:
        mode = parser.parse_args().fixture
        asyncio.run(run(mode))
    except (CheckFailed, OSError) as error:
        # Never print a returned object, child diagnostics or an OS path.
        print("FAIL", error if isinstance(error, CheckFailed) else type(error).__name__,
              file=sys.stderr)
        sys.exit(1)
    print("PASS MCP", VERSION, "QA local send/readback" if mode else "read-only")
