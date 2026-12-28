"""What tests/power/wayland.sh does to the compositor, spoken by hand so that it needs no library:

    wl.py move      moves the pointer a little, as a mouse does
    wl.py power     prints the monitors' power: "on on", "off off"...
"""
import os, socket, struct, sys

s = socket.socket(socket.AF_UNIX)
s.connect(os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ["WAYLAND_DISPLAY"]))
s.settimeout(5)
buf, last = b"", 2          # 1 is the display, 2 the registry
globals_, modes = [], {}


def send(obj, opcode, args=b""):
    s.sendall(struct.pack("=IHH", obj, opcode, 8 + len(args)) + args)


def text(t):
    raw = t.encode() + b"\0"
    return struct.pack("=I", len(raw)) + raw + b"\0" * (-len(raw) % 4)


def new():
    global last
    last += 1
    return last


def sync():
    """Reads what came until the compositor did all it was asked."""
    global buf
    done = new()
    send(1, 0, struct.pack("=I", done))
    while True:
        while len(buf) >= 8:
            obj, opcode, size = struct.unpack("=IHH", buf[:8])
            if len(buf) < size:
                break
            body, buf = buf[8:size], buf[size:]
            if obj == done:
                return
            if obj == 1 and opcode == 0:
                sys.exit("wl.py: protocol error %r" % body)
            if obj == 2 and opcode == 0:
                name, n = struct.unpack("=II", body[:8])
                globals_.append((name, body[8:8 + n - 1].decode()))
            elif obj in modes and opcode == 0:
                modes[obj] = struct.unpack("=I", body)[0]
        data = s.recv(65536)
        if not data:
            sys.exit("wl.py: no compositor")
        buf += data


def bind(name, interface):
    obj = new()
    send(2, 0, struct.pack("=I", name) + text(interface) + struct.pack("=II", 1, obj))
    return obj


def bind_one(interface):
    return next(bind(name, i) for name, i in globals_ if i == interface)


send(1, 1, struct.pack("=I", 2))
sync()
if sys.argv[1] == "move":
    manager, seat, pointer = bind_one("zwlr_virtual_pointer_manager_v1"), bind_one("wl_seat"), new()
    send(manager, 0, struct.pack("=II", seat, pointer))
    for step in (1, -1):
        send(pointer, 0, struct.pack("=Iii", 0, step * 256, 0))
        send(pointer, 4)
    sync()
else:
    manager = bind_one("zwlr_output_power_manager_v1")
    for name, interface in list(globals_):
        if interface == "wl_output":
            output, power = bind(name, interface), new()
            modes[power] = None
            send(manager, 0, struct.pack("=II", power, output))
    sync()
    print(" ".join({0: "off", 1: "on"}.get(m, "?") for m in modes.values()))
