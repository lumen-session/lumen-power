#!/bin/bash
# lumen-power in a Wayland session, on lumen-wm with two headless monitors: the black screen, the lock and the monitors
# off after the times in the settings, what holds that back, waking whatever happens to lumen-power, logind's Lock, a
# locker that dies, and the suspension by idleness. swaylock is a stub that says when it starts.
#
#   tests/power/wayland.sh PREFIX
set -u
PREFIX=${1:-/usr/local}
if [ ! -x "$PREFIX/libexec/lumen-idle" ]; then echo "1..0 # SKIP built without Wayland"; exit 0; fi
# an older lumen-wm, or one built without Wayland, is no compositor for this
if ! ldd "$PREFIX/bin/lumen-wm" 2>/dev/null | grep -q 'libwlroots-0\.18'; then
    echo "1..0 # SKIP no lumen-wm with Wayland on wlroots 0.18"; exit 0
fi
if [ -z "${POWER_TEST_BUS:-}" ]; then POWER_TEST_BUS=1 exec dbus-run-session -- "$0" "$@"; fi
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d) || exit 1
trap 'touch "$WORK/unlock.all"; kill $(jobs -p) 2>/dev/null; wait 2>/dev/null; sleep 0.3; rm -rf "$WORK"' EXIT
export HOME=$WORK/home XDG_CONFIG_HOME=$WORK/home/.config XDG_RUNTIME_DIR=$WORK/run NO_AT_BRIDGE=1 WORK
export PATH=$WORK/bin:$PREFIX/bin:$PATH LUMEN_POWER_MINUTE=1 LUMEN_POWER_TICK=1 CALLS=$WORK/calls
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=$WORK/system-bus SLEEPLOG=$WORK/sleeplog      # not the machine's logind
unset DISPLAY WAYLAND_DISPLAY LUMEN_BACKEND XDG_SESSION_ID
mkdir -p "$HOME/.config/lumen" "$WORK/bin"; mkdir -m 700 "$XDG_RUNTIME_DIR"; : >"$CALLS"; : >"$WORK/locks"
for c in systemctl loginctl dm-tool xset i3lock; do     # nothing here may touch the machine, nor X
    printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' "$c" >"$WORK/bin/$c"
done
cat >"$WORK/bin/swaylock" <<'EOF'
#!/bin/sh
# locks until there is a file "unlock"; with one "broken" it fails at once
echo "$$ $*" >>"$WORK/locks"
[ -e "$WORK/broken" ] && exit 1
exec 9>"$WORK/held"; flock -n 9 || exit 2       # the compositor refuses a second one
until [ -e "$WORK/unlock.all" ] || rm "$WORK/unlock" 2>/dev/null; do sleep 0.05; done
exit 0
EOF
chmod +x "$WORK/bin"/*
n=0 fails=0
ok() { n=$((n + 1)); if [ "$1" = 0 ]; then echo "ok $n - $2"; else fails=$((fails + 1)); echo "not ok $n - $2"; fi; }
until_() { local i; for i in $(seq 100); do "$@" && return 0; sleep 0.1; done; return 1; }
SETTINGS=$HOME/.config/lumen/settings.json
settings() {   # settings blank sleep off inactivity
    printf '{"power": {"/blank-on-ac": %s, "/dpms-on-ac-sleep": %s, "/dpms-on-ac-off": %s, "/inactivity-on-ac": %s},
  "_imported": ["xsettings", "keyboards", "keyboard-layout", "pointers", "power"]}' \
        "$1" "$2" "$3" "$4" >"$SETTINGS.new"; mv "$SETTINGS.new" "$SETTINGS"
}
move() { python3 "$HERE/wl.py" move; }
power() { [ "$(python3 "$HERE/wl.py" power)" = "$1 $1" ]; }
shows() {      # whether anything but black does
    grim -t ppm "$WORK/shot.ppm" && [ -n "$(tail -c +20 "$WORK/shot.ppm" | tr -d '\0' | head -c 1 | od -An -c)" ]
}
locks() { wc -l <"$WORK/locks"; }
locked() { [ "$(locks)" = "$1" ]; }                             # so many times so far
lockers() { [ "$(pgrep -cx -P "$(guards)" swaylock 2>/dev/null)" = "$1" ]; }
guards() { pgrep -d, -f "$PREFIX/share/lumen-wm/lumen_swaylock.py" || echo 1; }
unlock() { touch "$WORK/unlock"; until_ eval '[ ! -e "$WORK/unlock" ] && ! pgrep -f "$PREFIX/share/lumen-wm/lumen_swaylock.py" >/dev/null'; }

# a logind of our own on a system bus of our own
cat >"$WORK/bus.conf" <<EOF
<busconfig><type>system</type><listen>$DBUS_SYSTEM_BUS_ADDRESS</listen><auth>EXTERNAL</auth>
<policy context="default"><allow user="*"/><allow own="*"/><allow send_destination="*"/><allow eavesdrop="true"/></policy>
</busconfig>
EOF
dbus-daemon --config-file="$WORK/bus.conf" --nofork >/dev/null 2>&1 &
until_ test -S "$WORK/system-bus"
cat >"$WORK/logind.py" <<'EOF'
import os
from gi.repository import Gio, GLib

XML = """<node><interface name="org.freedesktop.login1.Manager">
<method name="Inhibit"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/>
<arg type="s" direction="in"/><arg type="h" direction="out"/></method>
<method name="GetSessionByPID"><arg type="u" direction="in"/><arg type="o" direction="out"/></method>
<method name="TestSleep"><arg type="b" direction="in"/></method>
<method name="TestLock"><arg type="s" direction="in"/></method>
<method name="TestActive"><arg type="b" direction="in"/></method>
</interface><interface name="org.freedesktop.login1.Session"><property name="Active" type="b" access="read"/>
</interface></node>"""
SESSION = "/org/freedesktop/login1/session/_37"
pipes = []
active = True


def note(line):
    with open(os.environ["SLEEPLOG"], "a") as f:
        f.write(line + "\n")


def method(conn, sender, path, iface, name, params, invocation):
    global active
    args = params.unpack()
    if name == "TestSleep":
        conn.emit_signal(None, path, iface, "PrepareForSleep", GLib.Variant("(b)", args))
    elif name == "TestLock":
        conn.emit_signal(None, SESSION if args[0] == "ours" else SESSION + "2", "org.freedesktop.login1.Session",
                         "Lock", None)
    elif name == "TestActive":
        active = args[0]
    elif name == "GetSessionByPID":
        note("session")
        invocation.return_value(GLib.Variant("(o)", (SESSION,)))
        return
    else:
        r, w = os.pipe()
        pipes.append(r)
        fds = Gio.UnixFDList.new()
        fds.append(w)
        os.close(w)
        invocation.return_value_with_unix_fd_list(GLib.Variant("(h)", (0,)), fds)
        return
    invocation.return_value(None)


c = Gio.bus_get_sync(Gio.BusType.SYSTEM)
manager, session = Gio.DBusNodeInfo.new_for_xml(XML).interfaces
c.register_object("/org/freedesktop/login1", manager, method, None, None)
c.register_object(SESSION, session, None, lambda *_: GLib.Variant("b", active), None)
Gio.bus_own_name_on_connection(c, "org.freedesktop.login1", Gio.BusNameOwnerFlags.NONE,
                               lambda *a: note("logind ready"), None)
GLib.MainLoop().run()
EOF
python3 -B "$WORK/logind.py" &
until_ grep -qs 'logind ready' "$SLEEPLOG"
logind() { gdbus call --system -d org.freedesktop.login1 -o /org/freedesktop/login1 \
               -m org.freedesktop.login1.Manager."$1" "$2" >/dev/null; }

# with a shelf, so that something shows
sed '/<shelf>/,/<\/shelf>/s|<enabled>no<|<enabled>yes<|' "$PREFIX/etc/xdg/openbox/rc.xml" >"$WORK/rc.xml"
LUMEN_BACKEND=wayland WLR_BACKENDS=headless WLR_RENDERER=${WLR_RENDERER:-pixman} WLR_HEADLESS_OUTPUTS=2 \
    XDG_STATE_HOME=$WORK/state XDG_CACHE_HOME=$WORK/cache lumen-wm --sm-disable --config-file "$WORK/rc.xml" >"$WORK/wm.log" 2>&1 &
wm=$!
until_ test -S "$XDG_RUNTIME_DIR/wayland-0" -o -S "$XDG_RUNTIME_DIR/wayland-1"
WAYLAND_DISPLAY=$(ls "$XDG_RUNTIME_DIR" | grep -m1 '^wayland-[0-9]*$'); export WAYLAND_DISPLAY
start() {
    : >"$SLEEPLOG"; lumen-power --daemon 2>>"$WORK/err" &
    daemon=$!
    until_ grep -q session "$SLEEPLOG"; sleep 0.5
}

# the black screen and the lock, then the monitors
settings 2 4 6 0
start
move; sleep 1.2; move       # somebody is there: it starts again
sleep 1.4; locked 0; ok $? "nothing happens before the time in the settings"
until_ locked 1; ok $? "the screen is locked once it is black"
[ "$(cut -d' ' -f2- "$WORK/locks")" = "-c 1b1e24" ]; ok $? "with swaylock"
power on; ok $? "the monitors still on"
if command -v grim >/dev/null; then     # the stub covers nothing: what shows is lumen-idle's
    until_ eval "! shows"; ok $? "and black"
else ok 0 "and black # SKIP no grim"; fi
until_ power off; ok $? "later they are off"
sleep 2.5; power off && locked 1; ok $? "and stay so, with that one lock"
move; until_ power on; ok $? "moving the pointer turns them on"
if command -v grim >/dev/null; then until_ shows; ok $? "and ends the black"
else ok 0 "and ends the black # SKIP no grim"; fi
unlock; move; sleep 1.2; locked 1; ok $? "it does not lock again after unlocking"
until_ locked 2; ok $? "but when nobody is there again"
move; unlock

# waking does not need lumen-power
settings 0 1 0 0
until_ power off; ok $? "the monitors alone, without a black screen before"
until_ locked 3; ok $? "it locks for that too"
kill -9 $daemon; wait $daemon 2>/dev/null
sleep 0.5; power off; ok $? "lumen-power dies with them off: they stay off"
move; until_ power on; ok $? "and come on for the pointer"
lockers 1; ok $? "still locked"
start; until_ power off; ok $? "another lumen-power goes on"
locked 3; ok $? "with the lock there was"
kill -9 $(pgrep -P $daemon -x lumen-idle)
sleep 0.2; power off; ok $? "its helper dies: they stay off"
move; until_ power on; ok $? "and come on"
until_ power off; ok $? "and the helper is started again"
kill -9 $daemon; wait $daemon 2>/dev/null; start
move; until_ power on; ok $? "a new lumen-power while they are off does not stop that either"
unlock

# a program that must keep the screen on, asked over D-Bus
settings 0 0 0 0; move; sleep 0.5; was=$(locks)
python3 -c '
import os, sys, time
from gi.repository import Gio, GLib
c = Gio.bus_get_sync(Gio.BusType.SESSION)
def call(name, args): return c.call_sync("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver",
                                         "org.freedesktop.ScreenSaver", name, args, None, 0, -1).unpack()
cookie = call("Inhibit", GLib.Variant("(ss)", ("video", "playing")))[0]
open(sys.argv[1] + ".asked", "w").close()
while not os.path.exists(sys.argv[1]): time.sleep(0.1)
call("UnInhibit", GLib.Variant("(u)", (cookie,)))' "$WORK/release" &
until_ test -e "$WORK/release.asked"
settings 1 2 0 0; sleep 3.5
locked "$was" && power on; ok $? "a program keeps the screen on"
touch "$WORK/release"
until_ power off && locked $((was + 1)); ok $? "until it lets go"
move; until_ power on; unlock

# logind's Lock (loginctl lock-session), and the sleep of the computer
settings 0 0 0 0; sleep 0.5; was=$(locks)
logind TestLock other; sleep 0.7; locked "$was"; ok $? "another session is locked, not this one"
logind TestLock ours; until_ locked $((was + 1)); ok $? "loginctl lock-session locks"
logind TestLock ours; logind TestSleep true; lumen-power --lock; sleep 1
locked $((was + 1)) && lockers 1; ok $? "once, however many ask"
logind TestSleep false
unlock; sleep 1; locked $((was + 1)); ok $? "and not again once unlocked"
lumen-power --lock; until_ locked $((was + 2)); ok $? "--lock locks too"
unlock
"$WORK/bin/swaylock" & until_ locked $((was + 3))      # one that was not started here
logind TestLock ours; sleep 0.7; locked $((was + 3)); ok $? "a swaylock started some other way is enough"
touch "$WORK/unlock"; until_ test ! -e "$WORK/unlock"

# a locker that dies leaves the session covered: another one has to come
was=$(locks); logind TestLock ours; until_ locked $((was + 1))
mkdir "$WORK/child"; cp "$(command -v sleep)" "$WORK/child/swaylock"
"$WORK/child/swaylock" 30 & child=$!       # swaylock has a child of the same name, that may outlive it
kill -9 "$(tail -1 "$WORK/locks" | cut -d' ' -f1)"
until_ locked $((was + 2)); ok $? "a swaylock that dies without unlocking is started again"
kill $child
kill -9 $daemon; wait $daemon 2>/dev/null
kill -9 "$(tail -1 "$WORK/locks" | cut -d' ' -f1)"
until_ locked $((was + 3)); ok $? "also when lumen-power is gone"
unlock; start
was=$(locks); touch "$WORK/broken"; logind TestLock ours; sleep 9
locked $((was + 6)); ok $? "but not for ever"
rm "$WORK/broken"; logind TestLock ours; until_ locked $((was + 7)); ok $? "and it can be asked again"
unlock

# another one that got the session first, while ours was on its way
touch "$WORK/broken"; was=$(locks); logind TestLock ours; until_ locked $((was + 1)); rm "$WORK/broken"
"$WORK/bin/swaylock" & sleep 1
touch "$WORK/unlock"; until_ test ! -e "$WORK/unlock"; was=$(locks); sleep 3.5
locked "$was"; ok $? "one that another locker was faster than does not lock again after that one"
touch "$WORK/unlock"; sleep 0.3; rm -f "$WORK/unlock"; was=$(($(locks) - 7))

# suspending: the compositor's idleness, not Xwayland's
: >"$CALLS"; move; logind TestActive false; settings 0 0 0 2; sleep 4.5
! grep -q . "$CALLS"; ok $? "it does not suspend while another console shows"
move; logind TestActive true; settings 0 0 0 3
for i in 1 2 3 4 5 6 7 8; do sleep 0.6; move; done
! grep -q . "$CALLS"; ok $? "it does not suspend while somebody is there"
until_ grep -q 'systemctl suspend' "$CALLS"; ok $? "but when nobody is"
: >"$CALLS"; logind TestSleep true; logind TestSleep false; sleep 2
! grep -q . "$CALLS"; ok $? "nor as soon as it resumes"
settings 0 0 0 0; until_ locked $((was + 8)); unlock

! grep -E 'Traceback|Error' "$WORK/err"; ok $? "with nothing to complain about"
! grep -v '^systemctl suspend' "$CALLS" | grep -q .; ok $? "and no tool of X11"

# without its helper the rest goes on
kill $daemon; wait $daemon 2>/dev/null
mkdir -p "$WORK/p/bin" "$WORK/p/share"; cp -r "$PREFIX/share/lumen-wm" "$WORK/p/share/"
sed "s|$PREFIX|$WORK/p|g" "$PREFIX/bin/lumen-power" >"$WORK/p/bin/lumen-power"
sed -i "s|$PREFIX|$WORK/p|g" "$WORK/p/share/lumen-wm/lumen_power_wayland.py"; chmod +x "$WORK/p/bin/lumen-power"
settings 1 2 0 0; was=$(locks); : >"$SLEEPLOG"
"$WORK/p/bin/lumen-power" --daemon 2>"$WORK/err2" &
daemon=$!
until_ grep -q session "$SLEEPLOG"; sleep 3
kill -0 $daemon && power on && locked "$was" && grep -q 'lumen-idle' "$WORK/err2"
ok $? "without lumen-idle it says so, and the screen stays on"
logind TestLock ours; until_ locked $((was + 1)); ok $? "and it still locks when asked"
unlock; kill $daemon; wait $daemon 2>/dev/null

# the end of the session
start; kill $wm; wait $wm
for i in $(seq 80); do kill -0 $daemon 2>/dev/null || break; sleep 0.1; done
! kill -0 $daemon 2>/dev/null; ok $? "it leaves with the compositor"
wait $daemon; ok $? "without an error, so that lumen-keep does not start it again"
echo "1..$n"
[ "$fails" = 0 ]
