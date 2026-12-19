#!/usr/bin/env bash
# Install a host from scratch with nixos-anywhere. ERASES THE TARGET DISK.
set -euo pipefail

server="${1:?usage: install.sh <host>}"

printf 'Connect as root? (y/N): '
read -r use_root
if [[ $use_root =~ ^[Yy]$ ]]; then
  target_host="root@$server"
else
  target_host="$server"
fi

# Until the install is done the target runs another OS (a rescue image, then
# nixos-anywhere's installer) whose host key is not the committed one that
# ~/.ssh/config checks this host against. Like nixos-anywhere, accept whatever
# it presents -- under an alias, so the committed key is never compared.
install_ssh_opts=(-o "HostKeyAlias=$server-install" -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no)

# The one mistake here that cannot be undone, and VPS images routinely present
# /dev/vda where bare metal had /dev/sda. Read the device from the evaluated
# config, so this cannot disagree with disko.
want=$(nix eval --raw ".#nixosConfigurations.$server.config.disko.devices.disk.main.device")
have=$(ssh "${install_ssh_opts[@]}" "$target_host" 'lsblk -dno PATH,SIZE,TYPE' | awk '$3 == "disk"')
# disko may name a /dev/disk/by-id link, while lsblk lists kernel names.
real=$(ssh "${install_ssh_opts[@]}" "$target_host" readlink -f "$want")

if ! grep -qE "^${real}[[:space:]]" <<<"$have"; then
  echo "ERROR: $server's disko.nix formats '$want', which the target does not have." >&2
  echo "Disks on $target_host:" >&2
  awk '{ print "  " $0 }' <<<"$have" >&2
  echo "Fix hosts/$server/disko.nix before installing." >&2
  exit 1
fi
echo "Disk check: $want ($real) present on $target_host."

echo "This ERASES $want on $target_host and installs $server."
read -r -p "Type the hostname to confirm: " confirm
if [[ $confirm != "$server" ]]; then
  echo "aborted" >&2
  exit 1
fi

extra_files=$(mktemp -d)
cleanup() { rm -rf "$extra_files"; }
trap cleanup EXIT

# Not every host has secrets; one without them is still installable.
if [ -d "hosts/$server/secrets" ]; then
  install -d -m755 "$extra_files/etc/ssh"

  # The host SSH key is the root of trust for sops-nix, which converts it to an
  # age identity at activation, so it must exist before the first boot. Take sops
  # from this flake's locked nixpkgs when the devShell's is absent; `nix-shell -p`
  # would need a channel a flakes-only machine has no reason to have.
  if command -v sops >/dev/null 2>&1; then
    sops_cmd=(sops)
  else
    sops_cmd=(nix run --inputs-from . "nixpkgs#sops" --)
  fi

  # Create the file before writing to it, so the key is never briefly readable.
  install -m 600 /dev/null "$extra_files/etc/ssh/ssh_host_ed25519_key"
  "${sops_cmd[@]}" decrypt "hosts/$server/secrets/ssh_host_ed25519_key" \
    >"$extra_files/etc/ssh/ssh_host_ed25519_key"

  # Only the private half is encrypted; decrypting a public key buys nothing.
  install -m 644 "hosts/$server/secrets/ssh_host_ed25519_key.pub" \
    "$extra_files/etc/ssh/ssh_host_ed25519_key.pub"
  extra_files_args=(--extra-files "$extra_files")
else
  echo "No hosts/$server/secrets -- installing without a pre-seeded host key."
  # Passing an empty --extra-files directory is not the same as omitting it.
  extra_files_args=()
fi

nix run .#nixos-anywhere -- \
  --generate-hardware-config nixos-generate-config \
  "./hosts/$server/hardware.nix" \
  "${extra_files_args[@]}" \
  --flake ".#$server" \
  --ssh-option "HostKeyAlias=$server-install" \
  --target-host "$target_host"
