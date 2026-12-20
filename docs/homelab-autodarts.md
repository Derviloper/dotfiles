# Autodarts (homelab)

Three USB cameras at the dartboard plug into homelab. `autodarts.service`
(`modules/nixos/autodarts.nix`) runs the Autodarts board client, which finds the
darts in the camera pictures and reports each throw to the Autodarts cloud. The
game itself is played at <https://play.autodarts.io>, which the touch display
shows on its Darts tab ([homelab-haos.md](homelab-haos.md), section 7).

The client is a closed-source binary, pinned by version and hash. It runs as the
system user `autodarts`, sandboxed and with access to cameras only, not as
`admin` with passwordless sudo the way upstream's installer sets it up.

## 1 Cameras

`autodarts` is in the `video` group, which owns `/dev/video*`, so the cameras
need no setup of their own. The Zigbee passthrough matches only its own dongle
and leaves them alone.

All three cameras stream at once. If one does not start and the journal shows
`No space left on device`, the USB bus it shares with the others has run out of
bandwidth. `lsusb -t` shows which bus each camera is on; move one to a port on
another bus.

## 2 First setup

The board needs a sign-in, its cameras assigned and a calibration. All three are
kept in `/var/lib/autodarts`. Set them up in the client's own terminal screen,
run as the service user with the service stopped, since both would open the
cameras:

```sh
sudo systemctl stop autodarts
sudo -u autodarts -H autodarts    # the terminal must be at least 62x15
sudo systemctl start autodarts
```

On that screen:

1. Sign in: scan the QR code with a phone, or open the address it shows, and
   check that the code matches.
1. Create a board, or claim the existing one after a reinstall.
1. Choose Camera 1 to Camera 3, then Calibrate. The board is ready when its
   status reads Throw.
1. Leave **Run as a service** unticked. It would set up a user unit for
   `autodarts`, which never logs in; `autodarts.service` is the service.

Then log in to play.autodarts.io on the display's Darts tab once, with the
on-screen keyboard behind ⌨ on the tab bar (homelab-haos.md, section 7), and
select this board.

## 3 Board Manager

The client serves its Board Manager on port 3180: camera picture settings and
what each camera sees. It has no authentication, so the firewall keeps the port
closed. From desktop01, tunnel to it:

```sh
ssh -N -L 3180:127.0.0.1:3180 homelab
```

and open <http://localhost:3180>.

## 4 Updates

The client offers its own updates (`autodarts update`), but it cannot replace a
binary in the Nix store. Update the pin in `modules/nixos/autodarts.nix`
instead, and do so when the board reports a new release: one far behind may stop
working with the Autodarts cloud. Read the release notes first, because a board
has needed a fresh sign-in after an update before.

```sh
curl -fsSL https://releases.autodarts.com/headless/downloads/latest.stable.json |
  jq -r '.platforms."linux-amd64".version'
nix store prefetch-file \
  https://releases.autodarts.com/headless/downloads/autodarts_<version>_linux-amd64.tar.gz
```

Set `version` and `hash` from those, then `just deploy homelab`.

## 5 State

`/var/lib/autodarts` holds the sign-in, the camera assignment and the
calibration, and nothing backs it up. After a reinstall, run section 2 again and
claim the existing board.

## Troubleshooting

```sh
systemctl status autodarts
journalctl -u autodarts -f
sudo -u autodarts -H autodarts diag
systemd-analyze security autodarts
nix shell nixpkgs#v4l-utils -c v4l2-ctl --list-devices
```

The unit is sandboxed. If a new release fails with permission errors in the
journal, loosen only the setting that blocks it.
