# lumen-power

lumen-power: screen blanking, suspend, the power button and low battery.

Part of [Lumen](https://github.com/lumen-session/lumen-session). Split out of `madkoding/lumen-wm`, with its history.

In an X11 session it drives the X server (`xset`, libXss) and leaves the locking to xss-lock, or to dm-tool. In a
Wayland session it speaks with the compositor through `lumen-idle`, a small program built when wayland-client,
wayland-scanner and wayland-protocols are there (`-Dwayland`), and locks with swaylock: when the screen goes black, when
`loginctl lock-session` asks and before the computer sleeps. `lumen-power --lock` locks in either.

`lumen-power --do ACTION` (`poweroff`, `reboot`, `suspend`, `hibernate` or `logout`) does it in a window that tells how it
goes, and why if it fails; it is what the start menu calls, and what the question of the power button turns into.

## Build

```sh
meson setup build --prefix=$PREFIX && meson install -C build
```

## Test

At run time and in its tests it uses: [lumen-common](https://github.com/lumen-session/lumen-common). From a checkout of
[lumen-session](https://github.com/lumen-session/lumen-session), with this repository in `components/lumen-power`:

```sh
./fetch.sh && ./build.sh $PREFIX lumen-power && ./test.sh $PREFIX lumen-power
```
