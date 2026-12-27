# Foudra Print Manager

[Foudra](https://foudra.com/) is a Manufacturing Resource Planning
(MRP II) system for managing the shop floor. It schedules purchase
orders and work orders to build what you want, when you want it.
It has an extensive API for adding third-party integrations, like this.

A daemon that drives 3D printers — Prusa printers over PrusaLink,
Bambu Lab printers in Developer Mode, and anything behind OctoPrint —
and keeps the Foudra MRP honest about what
they made and what they ate. Runs on a Raspberry Pi beside the printers.
Well, it runs on whatever hardware you have lying around that can access
the Foudra API over the Internet, and your printer(s).

One daemon drives the whole farm, each printer in a goroutine of its
own, so a slow upload to one never holds up the others.

## Installing from a package

On Raspberry Pi OS or Ubuntu, add the Kalopa Robotics apt repository
and install, in one go:

```sh
curl -fsSL https://download.kalopa.com/dpkg/setup.sh | sudo sh
```

or by hand, which is all that script does:

```sh
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL https://download.kalopa.com/dpkg/kalopa.gpg -o /etc/apt/keyrings/kalopa.gpg
echo "deb [signed-by=/etc/apt/keyrings/kalopa.gpg] https://download.kalopa.com/dpkg stable main" | \
    sudo tee /etc/apt/sources.list.d/kalopa.list
sudo apt update && sudo apt install foudra-printman
```

The packages are signed by the Kalopa Robotics key. To check the one
you fetched, `gpg --show-keys /etc/apt/keyrings/kalopa.gpg` should show
this fingerprint:

```
5986 06F5 883C 7DEF E61C  857B E7D3 4F4E 6826 0392
```

Upgrades then come with `apt upgrade`. Each GitHub
[release](https://github.com/kalopa/foudra_printman/releases) also has
the `.deb` files, for `sudo apt install ./foudra-printman_<version>_arm64.deb`:
`arm64` for 64-bit Pi OS and Ubuntu on a Pi, `armhf` for 32-bit Pi OS
(any Pi), `amd64` for a PC. Then:

```sh
sudoedit /etc/print-manager/env        # MRP_URL, MRP_API_KEY, PRINTER_KEY_…
sudo systemctl start print-manager && journalctl -fu print-manager
```

The service is enabled on install but does not start until the env file
has an API key. An upgrade keeps your env file and restarts the service.
Removing the package leaves `/var/lib/print-manager` (your G-code) and
the `print-manager` user in place.

`make deb` builds the same packages locally into `bin/deb`. A release is
`git tag vX.Y.Z && git push origin vX.Y.Z`, then, on the machine that
holds the signing key, `make publish`: it tests, builds, creates the
GitHub release, and adds the packages to the signed apt repository
(`packaging/apt/`), which it copies with `kubectl` into the web server
that serves it. Where that is, and which key signs, are set in a
`local.mk` beside the Makefile, kept out of git; the Makefile lists the
variables.

## Installing on a Pi by hand

First you'll need an API key on Foudra. Get one here:
https://yourcompany.foudra.com/api-keys.

A Pi Zero 2 W on the **64-bit** Raspberry Pi OS is plenty: the binary is
a few MB and idles at a few MB of memory. (`make build-pi32` for the
32-bit image.)

```sh
make build-pi && scp bin/pi/print-manager pi:/usr/local/bin/
ssh pi 'sudo useradd -r -s /usr/sbin/nologin print-manager; \
        sudo mkdir -p /etc/print-manager /var/lib/print-manager/gcode; \
        sudo chown -R print-manager /var/lib/print-manager'
scp deploy/print-manager.service pi:/tmp/ && ssh pi 'sudo mv /tmp/print-manager.service /etc/systemd/system/'
# /etc/print-manager/env (root:root 0600):
#   MRP_URL=https://yourcompany.foudra.com
#   MRP_API_KEY=<Your new API key - something like fdr_xxxxx>.
#   PRINTER_KEY_CORE_ONEP_1=<The private key for your printer>.
ssh pi 'sudo systemctl daemon-reload && sudo systemctl enable --now print-manager && journalctl -fu print-manager'
```

Upload each part's G-code to the MRP as a document (see below); the daemon
fetches it into `/var/lib/print-manager/gcode/`.

## Building

```sh
make build        # for this machine, into ./bin
make build-pi     # linux/arm64 static binary, into ./bin/pi
make check        # fmt, vet, test
```

Copy `bin/pi/print-manager` to the Pi with the environment file that
`deploy/print-manager.service` expects.

## Configuration

The daemon needs two things from the environment and discovers the rest:

| Variable | Meaning |
|---|---|
| `MRP_URL` | `https://yourcompany.foudra.com` |
| `MRP_API_KEY` | A key made under the MRP's *API keys* page, named for the printer farm |
| `PRINTER_KEY_<CODE>` | One per printer, named by its workstation code upper-cased, other characters as `_`: `PRINTER_KEY_CORE_ONEP_1`. |
| `GCODE_DIR` | Where G-code fetched from the MRP is kept, and where a custom-data file name resolves; default `/var/lib/print-manager/gcode` |
| `POLL_INTERVAL` | Default `15s` |

Which printers exist, and where, comes from the MRP: every **active,
automatic** workstation whose *Custom data* names a printer `url` is
driven. That JSON also says which driver to use, and carries the slicer
profile and the per-printer policy. A Prusa:

```json
{"driver": "prusalink", "url": "http://192.168.1.102", "profile": "core-one-0.4",
 "window": {"must_finish_in_window": true},
 "filament_policy": {"change_for_priority_at_or_above": 1}}
```

A printer behind OctoPrint:

```json
{"driver": "octoprint", "url": "http://octopi.local", "profile": "mk3s-0.4",
 "window": {"must_finish_in_window": true}}
```

A Bambu Lab printer:

```json
{"driver": "bambu", "url": "192.168.1.120", "serial": "01P00A000000001", "profile": "p2s-0.4",
 "bambu": {"use_ams": true, "ams_mapping": [0]}}
```

`driver` defaults to `prusalink`, and `prusalink_url` is still read in
place of `url`, so stations set up before there was a choice need no
change. `profile` is any name you like: it picks the G-code from the
part (below), so use one per printer type and nozzle. The `window` and
`filament_policy` blocks are optional.

**When a printer prints** is the workstation's hours in the MRP (on its
page, *Hours*), or the company week when it has none of its own, less
the company's closures: the same hours planning schedules it by. A
print starts only while the station is open, and with
`must_finish_in_window` only if it will also finish before the hours
end. Hours that meet are one stretch, so to print through the night end
one day at 24:00 (the form takes `00:00` as an end for midnight) and
start the next at 00:00; ending at 23:59 leaves a minute's gap, and a
long print won't start across it. The daemon asks for the hours when a
print is about to start and keeps the answer for ten minutes, so a
change in the MRP needs no restart. `print-manager printers` shows each
printer's hours as the daemon sees them. (`window.start`, `end` and
`timezone` were the daemon's own hours before workstations had any;
they are ignored now, with a warning at startup.)

The daemon also writes its own bookkeeping into this JSON
(`awaiting_clear_job`, `last_completed_job`, `run`). Leave those alone
while it is running.

### OctoPrint

- **The key:** in OctoPrint, *Settings → Application Keys* (or your
  user's API key under *User Settings*). Put it on the Pi as
  `PRINTER_KEY_<CODE>`.
- **G-code, not bgcode:** OctoPrint printers take plain `.gcode`, so
  give the part a G-code under the OctoPrint printer's profile:
  `{"gcode": {"mk3s-0.4": "bracket_PETG_MK3S.gcode"}}`.
- **Uploaded files are replaced.** Before each upload the daemon deletes
  any file of the same name in OctoPrint's local storage, then uploads
  afresh. The deletion clears the file's print history, which is how the
  daemon tells "a print has finished and its parts are on the bed" from
  "ready for a job" — OctoPrint itself just says *Operational* for both.
  Don't keep files you care about under the names the daemon uses.
- **No printer connected** (USB unplugged, printer off) reads as needing
  attention: the daemon logs it and starts nothing.
- **Testing without a printer:** OctoPrint's bundled virtual printer is
  enough. With an OctoPrint running and connected to it,

  ```sh
  export OCTOPRINT_URL=http://127.0.0.1:5000 OCTOPRINT_KEY=…
  go test -p 1 -run TestLive -v ./internal/octoprint/ ./internal/farm/
  ```

  prints, finishes, clears and cancels on it for real, and runs the
  farm loop through two beds. `-p 1` because both share the one printer.
  Without those variables the live tests are skipped.

### Bambu Lab

The daemon talks to Bambu printers the way Bambu Studio does on a LAN:
status from the printer's own MQTT broker (TLS, port 8883), files over
FTPS (port 990), prints started with an MQTT command. No cloud account,
no Bambu Connect, no SDK.

- **Developer Mode is required to print.** Bambu's firmware now refuses
  to start a print over the LAN from anything but its own software
  unless the printer is in *LAN Only* mode with *Developer Mode* on
  (see Bambu's [third-party integration](https://wiki.bambulab.com/en/software/third-party-integration)
  page). Status is still pushed without it, so a printer that isn't in
  Developer Mode shows up and is mirrored, but its prints fail to start
  and come back as an upload task.
- **What it costs.** Developer Mode keeps the printer off Bambu Cloud:
  no Bambu Handy, no cloud printing, no remote view from Bambu's apps.
  Bambu Studio and OrcaSlicer still work on the LAN. Anyone on that
  network with the access code has full control, so put the printers
  on their own VLAN or subnet next to the Pi.
- **The key** is the *access code* on the printer's screen (*Settings →
  LAN Only*), as `PRINTER_KEY_<CODE>`. It changes if LAN mode is toggled.
- **`serial`** is the printer's serial number (*Settings → Device*, or
  the label). It names the printer's MQTT topics, so it is required.
- **Files** are sliced `.gcode.3mf` from Bambu Studio or OrcaSlicer
  (*Export plate sliced file*), named under the Bambu printer's profile:
  `{"gcode": {"p2s-0.4": "bracket_PETG_P2S.gcode.3mf"}}`. The sidecar
  is `bracket_PETG_P2S.json` beside it. They go to the printer's storage
  (an SD card on most models) under the same name, replacing any file
  of that name.
- **`bambu` options**, all optional: `plate` (default 1), `use_ams` and
  `ams_mapping` (the file's filaments to AMS slots, in order; without
  `use_ams` the external spool feeds), `bed_levelling` (default true),
  `timelapse`, and `storage` — the URL prefix the printer opens uploads
  under, `file:///sdcard/` by default.
- **Checking a printer** without the MRP, read-only:

  ```sh
  BAMBU_CODE=12345678 print-manager printer -driver bambu -url 192.168.1.120 \
      -serial 01P00A000000001 -key-env BAMBU_CODE status
  ```

  This proves the address, serial and access code. It cannot prove
  Developer Mode: only starting a print does.

A printed part's G-code lives in the MRP, as a **G-code document** on
the part (the part's *Documents* page, or `POST /api/parts/{id}/documents`
with `type=gcode`). The MRP reads the printer model the slicer wrote into
the file at upload ("COREONE", "MK4S"), so a part can hold one file per
kind of printer. Each printer says which model it is in its workstation
JSON:

```json
{"driver": "prusalink", "url": "http://192.168.1.102", "profile": "core-one-0.4", "printer_model": "COREONE"}
```

and is sent the newest G-code document for that model in a format its
driver takes (`.bgcode` or `.gcode` for PrusaLink, `.gcode` for
OctoPrint, `.gcode.3mf` for Bambu). A printer without `printer_model`
uses the part's only G-code document, and asks for one when there are
several. The file is fetched once into `GCODE_DIR/mrp/<sha256>/` under
its own name, checked against the MRP's checksum, and fetched again only
when the document is replaced. Old copies are not pruned.

Copies per bed, the time estimate (for the window) and the filament in
grams (the actual) come from the file itself: PrusaSlicer records them
in a `.bgcode`'s metadata and a `.gcode`'s comments, one `objects_info`
entry per copy on the bed. Each print completes that many units and
charges the whole bed's filament to them. A sidecar `.json` beside a
file, if there is one, still overrides them.

`add-prints.py` in [foudra_tools](https://github.com/kalopa/foudra_tools)
slices an STL, renders it, and sets up the part with its G-code, STL,
image, filament BOM line and Print step.

The older way still works, for a part with no G-code document: name the
file in the part's custom data, by profile,
`{"gcode": {"core-one-0.4": "bow_node-case_PP_COREONE.bgcode"}}`. A bare
name resolves under `GCODE_DIR`, and a URL is fetched there once, without
credentials.

A printer key never goes in the MRP — it is full control of a hot
machine — so it lives only in `/etc/print-manager/env` on the Pi.
`print-manager printers` shows what would be driven and why anything
was skipped.
