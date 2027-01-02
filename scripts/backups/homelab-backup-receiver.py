#!/usr/bin/env python3
"""Token-authenticated TLS receiver for homelab PVC archives."""

from __future__ import annotations

import argparse
import hmac
import os
import socketserver
import ssl
import struct
import subprocess
from pathlib import Path

MAX_FRAME_SIZE = 1024 * 1024
MAX_HEADER_SIZE = 1024
ABORT_FRAME = 0xFFFFFFFF


def read_exact(stream, size: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < size:
        chunk = stream.read(size - len(chunks))
        if not chunk:
            raise EOFError("connection closed before the upload frame completed")
        chunks.extend(chunk)
    return bytes(chunks)


class Receiver(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, address, handler, *, root, token, allowed, tls_context):
        self.root = Path(root)
        self.token = token
        self.allowed = allowed
        self.tls_context = tls_context
        super().__init__(address, handler)

    def get_request(self):
        connection, address = super().get_request()
        try:
            secure_connection = self.tls_context.wrap_socket(
                connection, server_side=True
            )
        except Exception:
            connection.close()
            raise
        return secure_connection, address


class Handler(socketserver.StreamRequestHandler):
    def reply(self, message: str) -> None:
        self.wfile.write((message + "\n").encode("ascii", errors="replace"))
        self.wfile.flush()

    def handle(self) -> None:
        receiver: Receiver = self.server  # type: ignore[assignment]
        partial: Path | None = None
        compressor: subprocess.Popen | None = None

        try:
            self.request.settimeout(30)
            header = self.rfile.readline(MAX_HEADER_SIZE)
            fields = header.rstrip(b"\r\n").decode("ascii").split("\t")

            if len(fields) == 2 and fields[0] == "PING":
                if not hmac.compare_digest(fields[1], receiver.token):
                    self.reply("ERROR\tunauthorized")
                    return
                self.reply("PONG")
                return

            if len(fields) != 4 or fields[0] != "UPLOAD":
                self.reply("ERROR\tinvalid-header")
                return

            _, token, namespace, pvc = fields
            if not hmac.compare_digest(token, receiver.token):
                self.reply("ERROR\tunauthorized")
                return
            if (namespace, pvc) not in receiver.allowed:
                self.reply("ERROR\tunknown-volume")
                return

            self.request.settimeout(None)
            volume_dir = receiver.root / namespace
            volume_dir.mkdir(parents=True, exist_ok=True)
            partial = volume_dir / f"{pvc}.tar.zst.partial"
            if partial.exists():
                self.reply("ERROR\tpartial-output-exists")
                return

            total_bytes = 0
            complete = False
            with partial.open("xb") as output:
                compressor = subprocess.Popen(
                    ["zstd", "-T0", "-1", "-q", "-c"],
                    stdin=subprocess.PIPE,
                    stdout=output,
                    stderr=subprocess.DEVNULL,
                )
                assert compressor.stdin is not None

                while True:
                    frame_header = read_exact(self.rfile, 4)
                    frame_size = struct.unpack("!I", frame_header)[0]
                    if frame_size == 0:
                        complete = True
                        break
                    if frame_size == ABORT_FRAME:
                        exit_code = struct.unpack("!I", read_exact(self.rfile, 4))[0]
                        raise RuntimeError(f"sender tar exited with status {exit_code}")
                    if frame_size > MAX_FRAME_SIZE:
                        raise RuntimeError("sender frame exceeded the configured limit")

                    frame = read_exact(self.rfile, frame_size)
                    compressor.stdin.write(frame)
                    total_bytes += frame_size

                compressor.stdin.close()
                compressor_status = compressor.wait()
                compressor = None
                output.flush()
                os.fsync(output.fileno())

            if not complete or total_bytes == 0 or compressor_status != 0:
                raise RuntimeError("archive stream did not complete successfully")

            self.reply(f"HOMELAB_UPLOAD_OK\t{namespace}\t{pvc}\t{total_bytes}")
            print(f"received {namespace}/{pvc}: {total_bytes} bytes", flush=True)

        except Exception as error:
            if compressor is not None:
                try:
                    if compressor.stdin is not None:
                        compressor.stdin.close()
                except Exception:
                    pass
                if compressor.poll() is None:
                    compressor.terminate()
                try:
                    compressor.wait(timeout=5)
                except Exception:
                    compressor.kill()
            if partial is not None and partial.exists():
                try:
                    partial.unlink()
                except Exception:
                    pass
            print(f"receiver error: {error}", flush=True)
            try:
                self.reply("HOMELAB_UPLOAD_ERROR")
            except Exception:
                pass


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bind", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--certificate", type=Path, required=True)
    parser.add_argument("--private-key", type=Path, required=True)
    parser.add_argument("--ready-file", type=Path, required=True)
    args = parser.parse_args()

    token = args.token_file.read_text(encoding="ascii").strip()
    allowed = set()
    for line in args.manifest.read_text(encoding="ascii").splitlines():
        namespace, pvc = line.split("\t", 1)
        allowed.add((namespace, pvc))

    tls_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls_context.load_cert_chain(args.certificate, args.private_key)

    with Receiver(
        (args.bind, args.port),
        Handler,
        root=args.root,
        token=token,
        allowed=allowed,
        tls_context=tls_context,
    ) as server:
        args.ready_file.write_text(f"{server.server_address[1]}\n", encoding="ascii")
        os.chmod(args.ready_file, 0o600)
        print("receiver ready", flush=True)
        server.serve_forever(poll_interval=0.5)


if __name__ == "__main__":
    main()
