#!/usr/bin/env python3
"""Make ports published by this machine's containers available on its localhost.

Containers run on OrbStack's engine, outside this machine. The gateway says which
ports are published; connections to them are tunnelled through its socket.
"""
import json
import socket
import threading
import time

SOCKET = "/opt/ci-runner/run/ports.sock"


def dial(command):
    sock = socket.socket(socket.AF_UNIX)
    sock.connect(SOCKET)
    sock.sendall(command.encode() + b"\n")
    return sock


def copy(src, dst):
    try:
        while chunk := src.recv(65536):
            dst.sendall(chunk)
    except OSError:
        pass
    try:
        dst.shutdown(socket.SHUT_WR)
    except OSError:
        pass


def tunnel(client, port):
    try:
        with client, dial(f"CONNECT {port}") as remote:
            sender = threading.Thread(target=copy, args=(client, remote), daemon=True)
            sender.start()
            copy(remote, client)
            sender.join(timeout=5)
    except OSError:
        pass


def accept(listener, port):
    while True:
        try:
            client, _ = listener.accept()
        except OSError:
            return
        threading.Thread(target=tunnel, args=(client, port), daemon=True).start()


def listen(port):
    listeners = []
    for family, address in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        sock = socket.socket(family)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind((address, port))
            sock.listen(128)
        except OSError:
            sock.close()
            for other in listeners:
                other.close()
            raise
        listeners.append(sock)
        threading.Thread(target=accept, args=(sock, port), daemon=True).start()
    return listeners


def close(sock):
    # shutdown() wakes the thread blocked in accept(); close() alone would leave
    # the port in use until the next connection.
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    sock.close()


def watch(active):
    with dial("WATCH") as sock, sock.makefile("rb") as lines:
        for line in lines:
            message = json.loads(line)
            wanted = set(message["ports"])
            errors = []
            for port in set(active) - wanted:
                for sock_ in active.pop(port):
                    close(sock_)
            for port in wanted - set(active):
                try:
                    active[port] = listen(port)
                except OSError as error:
                    errors.append(f"{port}: {error.strerror}")
            if errors:
                print("cannot forward", errors, flush=True)
            sock.sendall(json.dumps({"seq": message["seq"], "errors": errors}).encode() + b"\n")


def main():
    active = {}
    while True:
        try:
            watch(active)
        except (OSError, ValueError):
            pass
        time.sleep(1)


if __name__ == "__main__":
    main()
