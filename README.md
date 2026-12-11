# Wattage

A menu bar app that shows how much power your Intel MacBook Pro is drawing, and helps you bring it down.

On Macs with two graphics chips, a single app can keep the AMD GPU running all day. Activity Monitor's CPU list won't show it, because the app itself is barely working. On the 16-inch MacBook Pro this was written for, one idle chat app was costing **9 to 13 W**. Quitting it took the Mac from about 33 W to 18 W on battery.

> **Beta.** Reports from other models are welcome. So far it has been tested on:
>
> - 16-inch MacBook Pro, 2019 (MacBookPro16,1), macOS 26
> - 15-inch MacBook Pro, 2016 (MacBookPro13,3), macOS 12

## What it does

- **Shows live power draw** in the menu bar, with a one-minute average and a split between CPU, AMD GPU and everything else. On battery, it also shows the time left.
- **Keeps the AMD GPU off.** *Intel graphics only* stops apps from turning it on.
- **Holds average draw down.** Set a target from 10 to 40 W. While you're over it, Wattage slows the busiest app, and restores it once there's room.
- **Keeps separate settings for battery and power adapter,** including Low Power Mode, and switches between them by itself. For example, go for battery life when unplugged, and full speed without overheating when plugged in.

Wattage itself uses almost no power.

## Requirements

- An Intel Mac. Graphics switching needs two graphics chips, as in 15- and 16-inch MacBook Pros.
- macOS 12 or later (*Open at Login* needs macOS 13)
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

**External displays need the AMD GPU.** They may go dark with *Intel graphics only* turned on, so turn it off before plugging one in. macOS stores this setting and Low Power Mode itself, so they stay set after you quit Wattage or restart. If you ever need to reset it by hand:

```sh
sudo pmset -a gpuswitch 2
```

**Changing graphics or Low Power Mode needs an admin password once.** macOS only lets root change these, so Wattage installs a rule at `/etc/sudoers.d/wattage`. It lets your user run exactly these commands without a password, where `-b` is battery and `-c` is power adapter:

```
/usr/bin/pmset -b gpuswitch 0          /usr/bin/pmset -c gpuswitch 0
/usr/bin/pmset -b gpuswitch 2          /usr/bin/pmset -c gpuswitch 2
/usr/bin/pmset -b lowpowermode 0       /usr/bin/pmset -c lowpowermode 0
/usr/bin/pmset -b lowpowermode 1       /usr/bin/pmset -c lowpowermode 1
```

The app never runs as root. The rule is only installed when you first change one of these settings.

**The average limit is a target, not a cap.** macOS gives apps no way to cap CPU power on Intel Macs, so Wattage runs busy apps in macOS's background mode instead. They ran 30 to 70% slower in testing, which may only save a few watts. It can't slow macOS itself. By default it:

- is off until you set it,
- leaves the app you're using alone, and
- tries to skip apps that are in a call or playing media. This isn't guaranteed, so add anything that must stay responsive to *Never Slow*.

## How it works

| | |
|---|---|
| Power readings | The Mac's own SMC sensors (`PSTR`, `PC0R`, `PG0R`), which any user can read |
| Graphics mode | `pmset gpuswitch`, where 0 is Intel only and 2 is automatic |
| Low Power Mode | `pmset lowpowermode` |
| Slowing an app | `taskpolicy -b -t 5 -l 5`, undone with `taskpolicy -B -t 0 -l 0` |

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

Turn off *Intel graphics only* for both power sources and quit Wattage, then:

```sh
make uninstall
```

## License

[MIT](LICENSE)
