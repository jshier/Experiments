# Python 2, in Autobahn's image: passes connections to a Unix socket on to a TCP port. relay.py SOCKET HOST:PORT
# One thread: two that hand PyPy's lock to each other take milliseconds for every message.
import errno
import os
import select
import socket
import sys

host, port = sys.argv[2].split(':')
if os.path.exists(sys.argv[1]):
    os.unlink(sys.argv[1])
listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
listener.bind(sys.argv[1])
listener.listen(128)

LIMIT = 1 << 20
peer, waiting, ended = {}, {}, set()


def close(one):
    for end in (one, peer.get(one)):
        if end in peer:
            del peer[end], waiting[end]
            ended.discard(end)
            end.close()


while True:
    # `waiting[x]` is what's to be written to x; `ended` holds those that say no more.
    readable = [s for s in peer if s not in ended and len(waiting[peer[s]]) < LIMIT]
    writable = [s for s in peer if waiting[s]]
    readable, writable, _ = select.select(readable + [listener], writable, [])
    for one in readable:
        if one is listener:
            client = listener.accept()[0]
            try:
                server = socket.create_connection((host, int(port)))
            except socket.error:  # It isn't up yet.
                client.close()
                continue
            server.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            for a, b in ((client, server), (server, client)):
                a.setblocking(0)
                peer[a], waiting[a] = b, b''
        elif one in peer:
            try:
                data = one.recv(1 << 18)
            except socket.error as error:
                if error.errno != errno.EAGAIN:
                    close(one)
                continue
            if data:
                waiting[peer[one]] += data
                writable.append(peer[one])
            else:
                ended.add(one)
                writable.append(peer[one])
    for one in set(writable):
        if one not in peer:
            continue
        try:
            if waiting[one]:
                waiting[one] = waiting[one][one.send(waiting[one]):]
            if not waiting[one] and peer[one] in ended:
                one.shutdown(socket.SHUT_WR)
                if one in ended:
                    close(one)
        except socket.error as error:
            if error.errno != errno.EAGAIN:
                close(one)
