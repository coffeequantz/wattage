# Wattage

A menu bar app that shows how much power your Intel MacBook Pro is drawing, and helps you bring it down.

On Macs with two graphics chips, a single app can keep the AMD GPU running all day. Activity Monitor's CPU list won't show it, because the app itself is barely working. On the 16-inch MacBook Pro this was written for, one idle chat app was costing **9 to 13 W**. Quitting it took the Mac from about 33 W to 18 W on battery.

> **Beta.** So far this has only been tested on one Mac: a 16-inch 2019 MacBook Pro (MacBookPro16,1) running macOS 26. The password step for graphics switching hasn’t been tested end to end yet. Reports from other models are welcome.

## What it does

- **Shows live power draw** in the menu bar, with a one-minute average and a split between CPU, AMD GPU and everything else.
- **Switches graphics mode.** *Intel Only* stops apps from turning on the AMD GPU. *Automatic* is the macOS default.
- **Holds average draw down.** Set a target from 10 to 40 W. While you're over it, Wattage slows the busiest app, and restores it once there's room.

Wattage itself uses almost no power.

## Requirements

- An Intel Mac. Graphics switching needs two graphics chips, as in 15- and 16-inch MacBook Pros.
- macOS 14 or later
- Xcode or its command line tools (`xcode-select --install`)

It does not work on Apple silicon.

## Install

```sh
git clone https://github.com/coffeequantz/wattage.git
cd wattage
make install
```

This builds Wattage, replaces any existing `/Applications/Wattage.app`, and opens it.

## Before you use it

**External displays need the AMD GPU.** They may go dark in *Intel Only*. Switch back to *Automatic* before plugging one in. The mode applies on battery and AC power, and stays set after you quit Wattage or restart. If you ever need to reset it by hand:

```sh
sudo pmset -a gpuswitch 2
```

**Switching graphics needs an admin password once.** macOS only lets root change this setting, so Wattage installs a rule at `/etc/sudoers.d/wattage`. It lets your user run exactly these two commands without a password:

```
/usr/bin/pmset -a gpuswitch 0
/usr/bin/pmset -a gpuswitch 2
```

The app never runs as root. Nothing is installed unless you switch graphics mode.

**The average limit is a target, not a cap.** macOS gives apps no way to cap CPU power on Intel Macs, and Wattage can't slow macOS itself. By default it:

- works only on battery,
- leaves the app you're using alone, and
- tries to skip apps that are in a call or playing media. This isn't guaranteed, so add anything that must stay responsive to *Never Slow*.

## How it works

| | |
|---|---|
| Power readings | The Mac's own SMC sensors (`PSTR`, `PC0R`, `PG0R`), which any user can read |
| Graphics mode | `pmset -a gpuswitch`, where 0 is Intel only and 2 is automatic |
| Slowing an app | `taskpolicy -t 5 -l 5`, undone with `taskpolicy -t 0 -l 0` |

If Wattage crashes while an app is slowed, it restores that app the next time it opens. Restarting the app works too.

## Command line

`make` also builds `build/wattmeter`, which breaks power down by app and shows what is asking for the AMD GPU:

```sh
./build/wattmeter               # live view until Ctrl-C, then an average
./build/wattmeter -i 10 -n 12   # twelve 10-second readings
./build/wattmeter -o log.csv    # also log to a file
```

Component watts are measured. Watts per app are estimates based on CPU time.

## Uninstall

Switch to *Automatic* and quit Wattage, then:

```sh
make uninstall
```

## License

[MIT](LICENSE)
