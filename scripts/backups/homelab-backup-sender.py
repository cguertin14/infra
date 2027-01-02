#!/usr/bin/env python3
"""Send a PVC tar stream to the local authenticated TLS receiver."""

from __future__ import annotations

import argparse
import hashlib
import hmac
import os
import socket
import ssl
import struct
import subprocess
import sys

CHUNK_SIZE = 1024 * 1024
ABORT_FRAME = 0xFFFFFFFF


def read_response(sock: ssl.SSLSocket) -> str:
    response = bytearray()
    while len(response) < 1024:
        chunk = sock.recv(1)
        if not chunk:
            break
        response.extend(chunk)
        if chunk == b"\n":
            break
    return response.decode("ascii", errors="replace").strip()


def connect(host: str, port: int, expected_fingerprint: str) -> ssl.SSLSocket:
    raw_socket = socket.create_connection((host, port), timeout=15)
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    secure_socket = context.wrap_socket(raw_socket, server_hostname=host)
    secure_socket.settimeout(None)

    certificate = secure_socket.getpeercert(binary_form=True)
    actual_fingerprint = hashlib.sha256(certificate).hexdigest()
    if not hmac.compare_digest(actual_fingerprint, expected_fingerprint.lower()):
        secure_socket.close()
        raise RuntimeError("receiver certificate fingerprint did not match")
    return secure_socket


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ping", action="store_true")
    args = parser.parse_args()

    host = os.environ["BACKUP_RECEIVER_HOST"]
    port = int(os.environ["BACKUP_RECEIVER_PORT"])
    token = os.environ["BACKUP_TOKEN"]
    fingerprint = os.environ["BACKUP_CERT_SHA256"]

    try:
        with connect(host, port, fingerprint) as sock:
            if args.ping:
                sock.sendall(f"PING\t{token}\n".encode("ascii"))
                if read_response(sock) != "PONG":
                    raise RuntimeError("receiver connectivity check failed")
                print("HOMELAB_RECEIVER_OK", flush=True)
                return 0

            namespace = os.environ["BACKUP_NAMESPACE"]
            pvc = os.environ["BACKUP_PVC"]
            source = os.environ.get("BACKUP_SOURCE", "/export")
            sock.sendall(f"UPLOAD\t{token}\t{namespace}\t{pvc}\n".encode("ascii"))

            tar_process = subprocess.Popen(
                ["tar", "-C", source, "-cf", "-", "."],
                stdout=subprocess.PIPE,
            )
            if tar_process.stdout is None:
                raise RuntimeError("could not read tar output")

            total_bytes = 0
            try:
                while True:
                    chunk = tar_process.stdout.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    sock.sendall(struct.pack("!I", len(chunk)))
                    sock.sendall(chunk)
                    total_bytes += len(chunk)
            except Exception:
                tar_process.terminate()
                tar_process.wait()
                raise

            tar_status = tar_process.wait()
            if tar_status == 0:
                sock.sendall(struct.pack("!I", 0))
            else:
                sock.sendall(struct.pack("!I", ABORT_FRAME))
                sock.sendall(struct.pack("!I", tar_status & 0xFFFFFFFF))
                raise RuntimeError(f"tar exited with status {tar_status}")

            response = read_response(sock)
            expected_prefix = f"HOMELAB_UPLOAD_OK\t{namespace}\t{pvc}\t"
            if not response.startswith(expected_prefix):
                raise RuntimeError("receiver did not confirm the completed archive")
            print(f"HOMELAB_UPLOAD_OK {namespace}/{pvc} {total_bytes} bytes", flush=True)
            return 0
    except Exception as error:
        print(f"homelab backup sender error: {error}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
