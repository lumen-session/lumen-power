#!/bin/bash
# lumen-power on Xvfb: the screen's and the monitors' times from the settings, kept on while a program asks
# (org.freedesktop.ScreenSaver), the suspension by idleness, and what the power button does.
#
#   tests/power/run.sh PREFIX
set -u
PREFIX=${1:-/usr/local}
if [ -z "${POWER_TEST_BUS:-}" ]; then POWER_TEST_BUS=1 exec dbus-run-session -- "$0" "$@"; fi
WORK=$(mktemp -d) || exit 1
trap 'kill $(jobs -p) 2>/dev/null; wait 2>/dev/null; rm -rf "$WORK"' EXIT
export HOME=$WORK/home XDG_CONFIG_HOME=$WORK/home/.config DISPLAY=${DISP:-:94} NO_AT_BRIDGE=1
export PATH=$WORK/bin:$PREFIX/bin:$PATH LUMEN_POWER_MINUTE=10 LUMEN_POWER_TICK=1 CALLS=$WORK/calls
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=$WORK/system-bus SLEEPLOG=$WORK/sleeplog      # not the machine's logind
unset WAYLAND_DISPLAY LUMEN_BACKEND       # an X11 session, whatever these run in
mkdir -p "$HOME/.config/lumen" "$WORK/bin"
for c in systemctl lumen-wm; do      # with a file "slow" they take their time, with one "broken" they fail
    printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\nwhile [ -e "%s/slow" ]; do sleep 0.05; done
[ ! -e "%s/broken" ] || { echo "Not today" >&2; exit 1; }\n' "$c" "$WORK" "$WORK" >"$WORK/bin/$c"
    chmod +x "$WORK/bin/$c"
    [ "$(command -v $c)" = "$WORK/bin/$c" ] || exit 1        # never the machine's
done
for c in dm-tool loginctl; do       # the lockers: nothing here may lock the machine
    printf '#!/bin/sh\necho "%s $*" >>"$SLEEPLOG"\n' "$c" >"$WORK/bin/$c"; chmod +x "$WORK/bin/$c"
done
n=0 fails=0
ok() { n=$((n + 1)); if [ "$1" = 0 ]; then echo "ok $n - $2"; else fails=$((fails + 1)); echo "not ok $n - $2"; fi; }
until_() { local i; for i in $(seq 100); do "$@" && return 0; sleep 0.1; done; return 1; }
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp >/dev/null 2>&1 &
for i in $(seq 50); do xprop -root >/dev/null 2>&1 && break; sleep 0.1; done
SETTINGS=$HOME/.config/lumen/settings.json
settings() {   # settings blank sleep off inactivity button
    printf '{"power": {"/blank-on-ac": %s, "/dpms-on-ac-sleep": %s, "/dpms-on-ac-off": %s, "/inactivity-on-ac": %s,
  "/power-button-action": %s}, "_imported": ["xsettings", "keyboards", "keyboard-layout", "pointers", "power"]}' \
        "$1" "$2" "$3" "$4" "$5" >"$SETTINGS.new"; mv "$SETTINGS.new" "$SETTINGS"
}
q() { xset q | tr -s ' ' | tr '\n' ' '; }

# a logind of our own on a system bus of our own: it notes the inhibitors taken and let go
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
<method name="TestSleep"><arg type="b" direction="in"/></method>
<signal name="PrepareForSleep"><arg type="b"/></signal></interface></node>"""


def note(line):
    with open(os.environ["SLEEPLOG"], "a") as f:
        f.write(line + "\n")


def released(fd, condition, what):
    note("released " + what)
    os.close(fd)
    return False


def method(conn, sender, path, iface, name, params, invocation):
    args = params.unpack()
    if name == "TestSleep":
        conn.emit_signal(None, path, iface, "PrepareForSleep", GLib.Variant("(b)", args))
        invocation.return_value(None)
        return
    what, mode = args[0], args[3]
    r, w = os.pipe()
    note("inhibit %s %s" % (what, mode))
    GLib.unix_fd_add_full(GLib.PRIORITY_DEFAULT, r, GLib.IOCondition.HUP, released, what)
    fds = Gio.UnixFDList.new()
    fds.append(w)
    os.close(w)
    invocation.return_value_with_unix_fd_list(GLib.Variant("(h)", (0,)), fds)


c = Gio.bus_get_sync(Gio.BusType.SYSTEM)
c.register_object("/org/freedesktop/login1", Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], method, None, None)
Gio.bus_own_name_on_connection(c, "org.freedesktop.login1", Gio.BusNameOwnerFlags.NONE,
                               lambda *a: note("logind ready"), None)
GLib.MainLoop().run()
EOF
python3 -B "$WORK/logind.py" &
until_ grep -qs 'logind ready' "$SLEEPLOG"
sleeping() {    # sleeping true|false: what logind says before and after it sleeps
    gdbus call --system -d org.freedesktop.login1 -o /org/freedesktop/login1 \
        -m org.freedesktop.login1.Manager.TestSleep "$1" >/dev/null
}
count() { grep -c "^$1" "$SLEEPLOG"; }
counts() { [ "$(count "$1")" = "$2" ]; }
settings 2 3 4 0 3
lumen-power --daemon 2>"$WORK/err" &
daemon=$!
until_ eval 'q | grep -q "timeout: 20 "'; ok $? "the screen blanks after the minutes in the settings"
NODPMS=0; q | grep -q 'does not have the DPMS' && NODPMS=1       # Xvfb has none
if [ $NODPMS = 0 ]; then
    q | grep -q 'Standby: 30 Suspend: 30 Off: 40'; ok $? "and the monitors sleep and go off"
    q | grep -q 'DPMS is Enabled'; ok $? "with DPMS on"
else
    ok 0 "and the monitors sleep and go off # SKIP no DPMS"; ok 0 "with DPMS on # SKIP no DPMS"
fi
settings 5 0 0 0 3
until_ eval 'q | grep -q "timeout: 50 "'; ok $? "a change in the settings applies at once"
if [ $NODPMS = 0 ]; then q | grep -q 'DPMS is Disabled'; ok $? "and no monitor time turns DPMS off"
else ok 0 "and no monitor time turns DPMS off # SKIP no DPMS"; fi

# a program that asks and stays, as a video player does, and lets go when it is done
python3 -c '
import os, sys, time
from gi.repository import Gio, GLib
c = Gio.bus_get_sync(Gio.BusType.SESSION)
cookie = c.call_sync("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver",
                     "Inhibit", GLib.Variant("(ss)", ("video", "playing")), None, 0, -1).unpack()[0]
open(sys.argv[1] + ".cookie", "w").write(str(cookie))
while not os.path.exists(sys.argv[1]):
    time.sleep(0.1)
c.call_sync("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver",
            "UnInhibit", GLib.Variant("(u)", (cookie,)), None, 0, -1)' "$WORK/release" &
until_ test -s "$WORK/release.cookie"; ok $? "a program can ask to keep the screen on"
until_ eval '! q | grep -q "timeout: 50 "'; ok $? "and it does not blank"
touch "$WORK/release"
until_ eval 'q | grep -q "timeout: 50 "'; ok $? "until it lets go"
python3 -c '
import gi
from gi.repository import Gio, GLib
c = Gio.bus_get_sync(Gio.BusType.SESSION)
c.call_sync("org.freedesktop.ScreenSaver", "/ScreenSaver", "org.freedesktop.ScreenSaver", "Inhibit",
            GLib.Variant("(ss)", ("a", "b")), None, 0, -1)'
until_ eval 'q | grep -q "timeout: 50 "'; ok $? "or goes away without doing so"

: >"$CALLS"
xdotool mousemove 5 5       # the idleness starts now
settings 0 0 0 1 3          # suspend after 1 "minute": 10 seconds
sleep 5; ! grep -q suspend "$CALLS"; ok $? "it does not suspend before"
for i in $(seq 100); do grep -q 'systemctl suspend' "$CALLS" && break; sleep 0.2; done
grep -q 'systemctl suspend' "$CALLS"; ok $? "the computer suspends when idle for as long as the settings say"
: >"$CALLS"; settings 0 0 0 0 3; lumen-power --button 2>/dev/null &
button=$!
sleep 1.5; ! grep -q . "$CALLS"; ok $? "the button asks, when it is set to ask"
xdotool search --onlyvisible --name '^Power$|^Energía$' >/dev/null; ok $? "with a window"
kill $button 2>/dev/null; wait $button 2>/dev/null
# Enter on the question, pressed without reading it, must not turn anything off
: >"$CALLS"; lumen-power --button 2>>"$WORK/err" &
button=$!
until_ eval 'xdotool search --onlyvisible --name "^Power$|^Energía$" >/dev/null'
sleep 0.5
xdotool search --onlyvisible --name '^Power$|^Energía$' windowfocus --sync; xdotool key Return
until_ eval '! kill -0 $button 2>/dev/null'; ok $? "Enter on the question closes it"
sleep 0.5; ! grep -q . "$CALLS"; ok $? "and does nothing to the computer"
kill $button 2>/dev/null
asks() { xdotool search --onlyvisible --name '^Power$|^Energía$' >/dev/null 2>&1; }
gone() { ! asks; }
leaves() { until_ eval '! kill -0 $button 2>/dev/null'; }
IMPORT=1; command -v import >/dev/null || IMPORT=0
colours() { [ $IMPORT = 0 ] || import -silent -window "$(xdotool search --onlyvisible --name '^Power$|^Energía$' | head -1)" "ppm:$WORK/shot-$1"; }
for pair in "4 poweroff" "1 suspend" "2 hibernate"; do
    : >"$CALLS"; settings 0 0 0 0 "${pair% *}"; lumen-power --button 2>>"$WORK/err" & button=$!
    until_ grep -q "systemctl ${pair#* }" "$CALLS"; ok $? "the button's action ${pair% *} runs ${pair#* }"
    if [ "${pair% *}" = 4 ]; then
        until_ asks; sleep 2.5; asks; ok $? "and says so until the computer is off"
        kill $button; wait $button 2>/dev/null
    else leaves; ok $? "and leaves when it does not come to sleep"; fi
done
# what was chosen in the question: the window stays, and says how it goes
: >"$CALLS"; touch "$WORK/slow"; settings 0 0 0 0 3; lumen-power --button 2>>"$WORK/err" & button=$!
size() { xdotool search --onlyvisible --name '^Power$|^Energía$' getwindowgeometry | grep Geometry; }
until_ asks; sleep 0.5; before=$(size)
xdotool search --onlyvisible --name '^Power$|^Energía$' windowfocus --sync
for i in 1 2 3 4 5; do xdotool key shift+Tab; done; sleep 0.3; xdotool key space       # from Cancel to Shut down
until_ grep -q 'systemctl poweroff' "$CALLS"; ok $? "Shut down in the question does so"
sleep 1; asks; ok $? "and the window stays meanwhile"
[ "$(size)" = "$before" ]; ok $? "of the same size"
colours 1; sleep 0.25; colours 2; [ $IMPORT = 0 ] || ! cmp -s "$WORK/shot-1" "$WORK/shot-2"; ok $? "with something that turns in it"
xdotool key space; xdotool key Return; sleep 0.5; [ "$(grep -c . "$CALLS")" = 1 ]; ok $? "that can't be asked twice"
touch "$WORK/broken"; rm "$WORK/slow"; sleep 1
kill -0 $button && asks; ok $? "when it fails the window is still there"
colours 1; sleep 0.25; colours 2; [ $IMPORT = 0 ] || cmp -s "$WORK/shot-1" "$WORK/shot-2"; ok $? "at rest"
xdotool key Return; leaves; ok $? "and Enter closes it"
# closed while it goes on
: >"$CALLS"; touch "$WORK/slow"; lumen-power --do reboot 2>>"$WORK/err" & button=$!
until_ grep -q 'systemctl reboot' "$CALLS"; ok $? "--do does it without asking"
until_ asks; sleep 0.5; xdotool search --onlyvisible --name '^Power$|^Energía$' windowfocus --sync; xdotool key Escape
until_ gone; ok $? "the window can be closed meanwhile"
rm "$WORK/slow"; until_ asks; ok $? "but comes back to say that it failed"
kill $button; wait $button 2>/dev/null; rm "$WORK/broken"
: >"$CALLS"; lumen-power --do logout 2>>"$WORK/err" & button=$!
until_ grep -q 'lumen-wm --exit' "$CALLS"; ok $? "--do logout ends the session"
kill $button; wait $button 2>/dev/null
lumen-power --do nothing 2>/dev/null; [ $? = 2 ]; ok $? "--do knows nothing else"
# asleep, until logind says that it is back
: >"$CALLS"; touch "$WORK/slow"; lumen-power --do suspend 2>>"$WORK/err" & button=$!
until_ grep -q 'systemctl suspend' "$CALLS"; until_ asks
sleeping true; rm "$WORK/slow"; sleep 3; asks; ok $? "the window stays while the computer goes to sleep"
sleeping false; leaves; ok $? "and closes when it is back"
: >"$CALLS"; settings 0 0 0 0 0; lumen-power --button; sleep 0.5; ! grep -q . "$CALLS"; ok $? "and 0 does nothing"
# the screen is locked before the computer sleeps, whoever asked for it
# once, or again if the suspension above outlasted the wait and it has resumed
until_ grep -q '^inhibit sleep delay' "$SLEEPLOG"; ok $? "it asks logind to wait before sleeping"
: >"$SLEEPLOG"
sleeping true
until_ grep -q '^dm-tool lock' "$SLEEPLOG"; ok $? "and locks the screen when logind is about to sleep"
sleep 0.5; counts 'released sleep' 0; ok $? "giving the locker a moment"
until_ counts 'released sleep' 1; ok $? "then lets logind go on"
sleeping false
until_ counts 'inhibit sleep delay' 1; ok $? "and asks it to wait again after resuming"
: >"$SLEEPLOG"
sleeping true; sleeping false       # a suspension that does not happen
sleep 4; counts 'released sleep' 0 && counts 'inhibit sleep delay' 0; ok $? "a sleep called off keeps the one it had"
sleeping true
until_ counts 'released sleep' 1; ok $? "which serves for the next"
sleeping false
# with xss-lock in the session, the locking is asked of it: dm-tool would be a second lock, and a second password
cp "$(command -v sleep)" "$WORK/bin/xss-lock"; "$WORK/bin/xss-lock" 60 &
locker=$!
kill $daemon; wait $daemon 2>/dev/null; : >"$SLEEPLOG"
lumen-power --daemon 2>>"$WORK/err" &
daemon=$!
until_ counts 'inhibit sleep delay' 1
sleeping true
until_ grep -q '^loginctl lock-session' "$SLEEPLOG"; ok $? "with xss-lock running, it locks through it"
! grep -q '^dm-tool' "$SLEEPLOG"; ok $? "and only through it"
sleeping false; kill $locker
# after resuming, the idleness from before the sleep is not counted again
kill $daemon; wait $daemon 2>/dev/null
: >"$CALLS"; : >"$SLEEPLOG"; settings 0 0 0 1 3          # suspend after 10 seconds
lumen-power --daemon 2>>"$WORK/err" &       # a new one: nothing remembered of the last suspension
until_ counts 'inhibit sleep delay' 1
xdotool mousemove 7 7
sleep 8; sleeping true; sleeping false
sleep 5; ! grep -q suspend "$CALLS"; ok $? "it does not suspend again as soon as it resumes"
for i in $(seq 100); do grep -q 'systemctl suspend' "$CALLS" && break; sleep 0.2; done
grep -q 'systemctl suspend' "$CALLS"; ok $? "but does once idle for that long again"
! grep -E 'Traceback|Error' "$WORK/err"; ok $? "with nothing to complain about"
echo "1..$n"
[ "$fails" = 0 ]
