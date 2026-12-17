#!/usr/bin/env python3
"""Exercise Niu against a disposable three-member set with a remapped primary.

Set NIU_MONGO_FAULT_PRIMARY_URL to the primary's plain mongodb:// loopback URL
with its mapped port, credentials and replicaSet. Omit directConnection.
Set NIU_MONGO_FAULT_SECONDARY_PORT to a reachable secondary's loopback port.
The advertised primary address must be unreachable from this Mac.
Run after swift build. Pass --full-timeout to also wait out the real 300 s limit.
"""
import asyncio
import os
from pathlib import Path
import struct
import sys
import tempfile
from urllib.parse import parse_qs, urlsplit


async def frame(reader):
    head = await reader.readexactly(4)
    size, = struct.unpack("<i", head)
    if not 26 <= size <= 48 * 1024 * 1024:
        raise ValueError("Invalid MongoDB frame size")
    return head + await reader.readexactly(size - 4)


async def test(mode, primary, secondary):
    counts = {"find": 0, "update": 0}
    finished = asyncio.Event()

    async def relay(client, downstream):
        upstream = None
        try:
            server, upstream = await asyncio.open_connection("127.0.0.1", primary.port)
            while True:
                request = await frame(client)
                # OP_MSG header, flags, section kind, BSON length and first element type.
                command = request[26:request.index(b"\0", 26)].decode()
                if command in counts:
                    counts[command] += 1
                if mode == "partial" and command == "update" and counts[command] == 1:
                    upstream.write(request[:len(request) // 2])
                    await upstream.drain()
                    return
                upstream.write(request)
                await upstream.drain()
                reply = await frame(server)
                if mode == "lostReply" and command == "update" and counts[command] == 1:
                    return
                if mode in ("timeout", "fullTimeout") and command == "find" and counts[command] == 1:
                    await finished.wait()
                    return
                downstream.write(reply)
                await downstream.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            if upstream:
                upstream.close()
            downstream.close()

    listener = await asyncio.start_server(relay, "127.0.0.1", 0)
    async with listener:
        port = listener.sockets[0].getsockname()[1]
        # A retry on the second seed must pass through the same counter.
        route = f"127.0.0.1:{port},localhost:{port}"
        if mode in ("secondary", "mapped"):
            route = f"127.0.0.1:{secondary}"
            if mode == "mapped":
                route += f",127.0.0.1:{primary.port}"
        user, sep, _ = primary.netloc.rpartition("@")
        probe = primary._replace(netloc=user + sep + route).geturl()
        build = Path(__file__).resolve().parents[1] / ".build" / "debug"
        env = {k: v for k, v in os.environ.items() if not k.startswith("NIU_")}
        env.update(DYLD_FRAMEWORK_PATH=str(build), NIU_SELFTEST_ONLY="drivers", NIU_MONGO_TEST="1",
                   NIU_MONGO_CONTROL_URL=primary.geturl() + "&directConnection=true",
                   NIU_MONGO_FAULT_URL=probe, NIU_MONGO_FAULT=mode)
        with tempfile.TemporaryDirectory() as profile:
            process = await asyncio.create_subprocess_exec(
                str(build / "Niu"), "--profile", profile, "--selftest", "-ApplePersistenceIgnoreState", "YES",
                env=env, stdout=asyncio.subprocess.PIPE)
            try:
                output, _ = await asyncio.wait_for(process.communicate(), 340 if mode == "fullTimeout" else 60)
            finally:
                finished.set()
                if process.returncode is None:
                    process.kill()
                    await process.wait()
    for line in output.decode().splitlines():
        if line.startswith("FAIL") or any(marker in line for marker in (
                "read timeout closes", "independent primary check", "refused write finish", "reach the mapped primary")):
            print(line)
    observed = {"partial": "update", "lostReply": "update", "timeout": "find", "fullTimeout": "find"}.get(mode)
    if process.returncode or (observed and counts[observed] != 1):
        raise SystemExit(f"FAIL {mode} {counts}")
    print(f"OK   {mode}" + (f" ({observed} sent once)" if observed else ""), flush=True)


async def main():
    primary = urlsplit(os.environ["NIU_MONGO_FAULT_PRIMARY_URL"])
    secondary = int(os.environ["NIU_MONGO_FAULT_SECONDARY_PORT"])
    options = {k.lower() for k in parse_qs(primary.query)}
    if (primary.scheme != "mongodb" or primary.hostname not in ("127.0.0.1", "localhost")
            or not primary.port or "replicaset" not in options or options & {"directconnection", "tls", "ssl"}):
        raise SystemExit("Expected a plain local primary URL with replicaSet")
    for mode in ("secondary", "mapped", "partial", "lostReply", "timeout"):
        await test(mode, primary, secondary)
    if "--full-timeout" in sys.argv:
        await test("fullTimeout", primary, secondary)


if __name__ == "__main__":
    asyncio.run(main())
