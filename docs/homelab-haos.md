# Home Assistant OS VM (homelab)

The host configuration provides everything HAOS needs declaratively: a `br0` LAN
bridge over `enp2s0`, `libvirtd` with `admin` in the `libvirtd` group, USB
passthrough for the dongles, and the VM itself.

Only the **VM's disk is mutable state**: HAOS self-updates and continuously
writes to it, so its qcow2 lives in `/var/lib/libvirt/images`, **not** in the
Nix store. A redacted dump of the domain is kept at
[haos-domain.xml.example](haos-domain.xml.example).

## 1 Provisioning

On a fresh install, `haos-provision.service` downloads the latest HAOS KVM image,
grows it to 64G, creates the `haos` domain with `virt-install` on `br0`, marks it
autostart and adds the USB dongles to it. The MAC comes from the sops secret
`haos/mac`, so the router's DHCP reservation keeps working. Once the image exists
the unit does nothing.

The VM gets 4 GiB and 4 vCPUs, sized for this host (16 GiB / 4-core N150). Home
Assistant's working set is about 2 GiB, so 4 GiB leaves it headroom and the
rest to the host's own services (InfluxDB). Without the cap the guest fills
every GiB it is given with page cache, which the host never gets back.

Resize later without recreating the VM. To shrink, lower the current size
before the maximum; to grow, the other way round:

```sh
virsh --connect qemu:///system setmem    haos 4GiB --config
virsh --connect qemu:///system setmaxmem haos 4GiB --config
```

Then shut the guest down and start it again. A reboot from inside Home Assistant
keeps the same QEMU process, and with it the old size. `setmem --live` resizes a
running guest right away through the memory balloon, but only up to the maximum
it was started with. `setvcpus --config` likewise needs that shutdown and
start.

## 2 Reach Home Assistant

First boot takes a few minutes while HAOS prepares its partitions, then open
<http://homeassistant.local:8123> (or `http://<vm-ip>:8123`). Find the VM's IP
from its MAC:

```sh
virsh --connect qemu:///system domiflist haos   # note the MAC
ip neigh show dev br0                            # or check the router's DHCP leases
```

Create a DHCP reservation for that MAC in the router so the address is stable, and
use Home Assistant's own backup system with an off-machine copy — the qcow2 on the
same box is not disaster recovery (section 8).

## 3 USB radios (Zigbee / Z-Wave / Bluetooth)

The dongles are listed in `haosUsbDevices` in `modules/nixos/libvirt-haos.nix`,
matched by vendor:product ID. For each one the host keeps its own serial driver
off the device and re-attaches it to the running VM on every boot and every
replug, so reconnecting a dongle needs no VM restart.

To add one, find its IDs (`nix shell nixpkgs#usbutils -c lsusb`), add an entry
there and `just deploy homelab`. `haos-provision` only adds dongles to a domain
it creates, so on the existing VM also add it to the domain by hand, or it is
missing whenever the VM itself is started:

```sh
virsh --connect qemu:///system shutdown haos
virsh --connect qemu:///system edit haos     # add the <hostdev> below inside <devices>
virsh --connect qemu:///system start haos
```

```xml
<hostdev mode="subsystem" type="usb" managed="yes">
  <source startupPolicy="optional"><vendor id="0x1a86"/><product id="0x55d4"/></source>
</hostdev>
```

`startupPolicy="optional"` lets the VM boot even when a dongle is unplugged —
libvirt skips any missing device instead of refusing to start the whole guest.
Without it (the default, `mandatory`), an absent USB radio blocks the VM from
starting.

## 4 Host metrics (Glances)

The host runs Glances on port 61208, reachable from the LAN only. In Home
Assistant add the **Glances** integration with host `homelab.local` (or the
host's IP), port `61208`, no username/password, SSL off.

## 5 Long-term history (InfluxDB)

The host runs InfluxDB 2 on port 8086, reachable from the LAN only. Its state
lives in `/var/lib/influxdb2` on the internal SSD. The org `homelab`, the bucket
`homeassistant` (unlimited retention) and a write-only token for Home Assistant
are provisioned from sops, so nothing is clicked together on the InfluxDB side.

1. Print the token, and the admin password for the web UI (user `admin`):

   ```sh
   sops decrypt --extract '["influxdb2"]["homeassistantToken"]' hosts/homelab/secrets/sops.yaml
   sops decrypt --extract '["influxdb2"]["adminPassword"]' hosts/homelab/secrets/sops.yaml
   ```

1. Home Assistant wants the organization **ID**, not its name: log in at
   <http://homelab.local:8086> and copy it from the URL, after `/orgs/`.

1. In Home Assistant add the **InfluxDB** integration, pick 2.x, and enter URL
   `http://homelab.local:8086`, that organization ID, bucket `homeassistant` and
   the token.

By default every entity's state changes are written. Include/exclude filters
are YAML-only (`influxdb:` in `configuration.yaml`).

It used to live on the external USB HDD. In December 2026 that drive's USB link
wedged: ext4 went read-only and InfluxDB stopped recording, while the unit kept
reporting `active`, and the drive answered nothing -- not even SMART -- until it
was unplugged. SMART was clean afterwards. It is backed up nightly to that HDD
(section 8).

## 6 Public access (Cloudflare Tunnel)

`cloudflared-tunnel-homelab.service` keeps an outbound tunnel to Cloudflare and
serves <https://ha.derviloper.de> from `http://192.168.178.206:8123`. Nothing
listens publicly: no router port forward, no firewall rule. TLS ends at
Cloudflare's edge. This puts Home Assistant's login page on the internet, and its
own authentication is the only gate, so turn on multi-factor authentication for
every user.

The tunnel is created once, from desktop01:

```sh
nix shell nixpkgs#cloudflared
cloudflared tunnel login                               # browser; pick derviloper.de
cloudflared tunnel create homelab                      # writes ~/.cloudflared/<tunnel-id>.json
cloudflared tunnel route dns homelab ha.derviloper.de  # proxied CNAME to the tunnel
```

Store that JSON as `cloudflared/credentials` in `hosts/homelab/secrets/sops.yaml`
(docs/secrets.md), deploy, then delete `~/.cloudflared`. Its `cert.pem` can
create and delete tunnels and DNS records for the whole zone; `tunnel login`
issues a new one when you next need it.

Home Assistant answers 400 to proxied requests until it trusts the proxy. Add
this to its `configuration.yaml` (File editor add-on) and restart it:

```yaml
http:
  use_x_forwarded_for: true
  trusted_proxies:
    - 192.168.178.205 # homelab's br0 address, where cloudflared connects from
```

Both addresses come from the router's DHCP, so homelab needs a reservation as
well as the VM. Then set **Settings → System → Network → Home Assistant URL →
Internet** to `https://ha.derviloper.de` so the companion apps use it away from
home.

To publish another LAN service, add an `ingress` entry in
`hosts/homelab/default.nix` and route its hostname the same way:
`cloudflared tunnel route dns homelab <hostname>`.

## 7 Touch display

A 1920×1080 touch panel on HDMI shows Home Assistant and the Autodarts
scoreboard ([homelab-autodarts.md](homelab-autodarts.md)), with a tab bar along
its bottom edge to switch between them (`modules/nixos/kiosk.nix`). Each page in
`local.kiosk.pages` (`hosts/homelab/default.nix`) gets its own bspwm desktop and
its own Chromium in kiosk mode. lightdm logs `admin` straight into that bspwm
session, whose bspwmrc starts the systemd user units: `kiosk-browser-<page>` for
each page, `kiosk-bar` (the tab bar, in eww), `kiosk-presence` and `kiosk-idle`
(both below). Point the Home Assistant page at a dashboard path to show a
dedicated touch dashboard instead of the default one. There is no cursor and no
keybinding; the USB touch controller needs no setup.

Tapping the other tab switches to it instantly, since both pages keep running.
Tapping the tab already shown reloads its page by restarting that browser. That
is the way back from a page that got stuck, say on a tab a link opened, which
nobody could close from the screen.

Tapping a text field opens an on-screen keyboard (Onboard, in the
`kiosk-keyboard` unit) above the bar, for player names, logins and the like, and
leaving the field hides it. The pages shrink to make room. The ⌨ button at the
right end of the bar opens and hides it by hand; opened that way, it stays until
⌨ or its own ✕ hides it. Use ⌨ where the keyboard does not come up by itself,
such as in rich text editors. It shows and types X's layout, which is German, as
does a USB keyboard plugged into homelab. Its settings are locked in
`modules/nixos/kiosk.nix`.

The keyboard has Ctrl, Alt and Win keys, so Chromium's shortcuts work: Ctrl+W
closes a page, which comes back by itself, Ctrl+N opens a browser window with an
address bar, and Ctrl+Shift+Del can clear the logins. Tapping the active tab
closes any extra window along with the page it reloads. Only Ctrl+Alt+F1 to F12
do nothing, since a text console has no on-screen keyboard to leave it with.

Each page needs a login once. Its Chromium profile
(`~/.config/chromium-kiosk-<page>`) keeps the session, so it survives reboots
and restarts. Log in on the screen with the on-screen keyboard:

- **Home Assistant:** with a non-admin user created for the display. Do not use
  the `trusted_networks` auth provider for homelab's address instead:
  cloudflared connects from that same address.
- **Darts:** with your Autodarts account, then select homelab's board.

A presence sensor switches the panel on when someone is there and off when nobody
is. An ESP32 with an LD2410C radar (its firmware is a project of its own,
`esp32presence`) publishes `ON` or `OFF` to `presence/display/state` on Home
Assistant's Mosquitto add-on, on every change and every 30 seconds.
`kiosk-presence` subscribes to that and switches the HDMI signal with DPMS. Home
Assistant shows the sensor as "Display presence", where you set how far it looks
and how long it waits before `OFF`, but plays no part in switching the panel.

The sensor is the only thing that can wake the panel, which powers down its touch
controller as soon as the HDMI signal stops. So when `kiosk-presence` hears
nothing for 90 seconds, because the sensor, the Wi-Fi, the broker or the VM is
down, it switches the panel on and leaves the rest to `kiosk-idle`: after 10
minutes without a touch that dims the picture to black, with the backlight still
on, and the next touch brings it back. That touch also lands on the page or the
tab bar, so keep buttons away from where people tap to wake it. While the sensor
reports someone, `kiosk-idle` never dims.

homelab logs in to the broker as `mqtt`, the user the sensor uses too, with the
password from `mqtt/password` (docs/secrets.md).

A touch cannot wake a panel without a signal, so X also drives `HDMI-1` at
1920×1080 from the start (`xrandrHeads` in `hosts/homelab/default.nix`): X leaves
an output dark that was disconnected when it started, so a panel switched on
after homelab booted would otherwise stay black.

The display shares the session of `admin`, who has passwordless sudo. Anyone at
the panel gets those browsers and nothing else, even with a USB keyboard --
there is no terminal binding, and the flake gives `admin` no password for a
console login -- but treat physical access to the box as access to the host.

The units restart on their own if they crash or are killed. Run these on homelab:

```sh
systemctl --user status 'kiosk-*'                  # as admin
journalctl --user -u 'kiosk-*'
sudo systemctl restart display-manager             # restart the whole session
DISPLAY=:0 xset q                                  # DPMS: Standby, Suspend and Off must be 0
DISPLAY=:0 xset dpms force on                      # switch the panel on by hand
DISPLAY=:0 xinput list                             # the SiS touch controller
```

## 8 Backups

Only two things on homelab cannot be rebuilt from this repo and are worth
keeping, and both are backed up to the HDD under `/mnt/hdd/backups`. Everything
else -- the OS, every secret, the VM's definition -- comes back from the flake:
`haos-provision` creates an empty HAOS VM, and a Home Assistant backup is
restored into it. The Autodarts board's sign-in and calibration are not backed
up; setting them up again takes minutes
([homelab-autodarts.md](homelab-autodarts.md)).

**Home Assistant** writes its own backups to an NFS share on homelab, which only
the VM's address can mount. Set it up once in Home Assistant:

1. **Settings → System → Storage → Add network storage**: name `homelab`, usage
   Backup, server `192.168.178.205`, protocol NFS, remote share path
   `/mnt/hdd/backups/homeassistant`.
1. **Settings → System → Backups**: automatic backups daily, with `homelab` among
   the locations, and as many kept as you like (the disk has terabytes free).
1. Download the emergency kit with the backup encryption key, and keep it
   somewhere other than homelab. Without it the backups cannot be restored.

**InfluxDB**: `influxdb2-backup.timer` takes a full backup at 03:30 into
`/mnt/hdd/backups/influxdb2/<timestamp>` and keeps the newest 30. To restore,
start a fresh, provisioned InfluxDB and run, on homelab:

```sh
INFLUX_TOKEN=$(sudo cat /run/secrets/influxdb2/adminToken) \
  nix shell nixpkgs#influxdb2-cli -c influx restore --full /mnt/hdd/backups/influxdb2/<timestamp>
```

`--full` replaces all metadata, tokens included, with the backed-up ones, which
are the same tokens sops provisions.

With the HDD missing, both fail visibly rather than writing to the SSD:
`influxdb2-backup` and `nfs-server` show up in `systemctl --failed`, and Home
Assistant raises a repair issue for its storage. All of this is on the same box,
so it covers a dead SSD or a mistake, not losing homelab itself. There is no
off-machine copy yet.

## Maintenance

```sh
virsh --connect qemu:///system list --all
virsh --connect qemu:///system start|shutdown|reboot|console haos
journalctl -u libvirtd
```

## Why `modules/nixos/libvirt-haos.nix` looks the way it does

That module is deliberately verbose. It encodes two failure modes that are not
obvious from the code:

- `libvirt-guests` suspends the domain to disk on shutdown and restores it on
  boot, and the save image embeds the **host** USB bus/devnum the dongle had when
  it was last attached. After a reboot the dongle re-enumerates with a different
  devnum, the restored domain finds nothing at the recorded address, and
  `startupPolicy='optional'` silently drops the hostdev -- the guest comes up
  with no radio.
- Issuing `virsh` calls into a just-started `libvirtd` has segfaulted the daemon,
  and `libvirt-guests.service` is `Type=exec`, so systemd calls it "started"
  roughly 25s before the guest is actually running. Hence the polling loop rather
  than plain unit ordering.

Do not "tidy" it without reproducing both.
