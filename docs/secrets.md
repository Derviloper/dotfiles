# Secrets

Secrets are encrypted with [sops](https://github.com/getsops/sops) and decrypted
at activation by [sops-nix](https://github.com/Mic92/sops-nix).

## Recipient model

Every rule in [`.sops.yaml`](../.sops.yaml) has **two** recipients:

- the **host's own SSH host key**, converted to an age identity by sops-nix at
  activation. This is why `scripts/install.sh` places
  `/etc/ssh/ssh_host_ed25519_key` via `nixos-anywhere --extra-files` before the
  first boot -- it is the single bootstrap step, and it avoids needing a second
  secret to smuggle onto a new machine.
- an **admin key** (`~/.config/sops/age/keys.txt`) that can decrypt everything.

The admin key is not optional. A secret encrypted to a host key alone can only
be edited on that host, and becomes permanently undecryptable if the host is
lost. Keep the admin key backed up offline.

Deriving a host's age recipient:

```sh
ssh-to-age < /etc/ssh/ssh_host_ed25519_key.pub
```

## Editing

```sh
nix develop                       # sops, age, ssh-to-age
sops hosts/homelab/secrets/sops.yaml
```

After changing recipients in `.sops.yaml`, re-key existing files:

```sh
sops updatekeys hosts/homelab/secrets/sops.yaml
```

On server01, `sealed-secrets-key.yaml` is a file of its own next to `sops.yaml`
and names its own `sopsFile`.

## Adding a secret

1. `sops hosts/<host>/secrets/sops.yaml` and add the key.
1. Declare it under `sops.secrets.<name>` in the host's `default.nix` with
   `owner`, `mode`, `path` as needed.
1. Deploy.

## Provisioned out of band

**The personal SSH keypair** (`~/.ssh/id_ed25519`) is deliberately not in this
repo. The same public key is in `authorizedKeys` for every host's primary user,
and every host sets `wheelNeedsPassword = false` -- so that one key is root on
the whole fleet. `just bootstrap` installs it (see [install.md](install.md)),
and `modules/home/git.nix` expects it at `~/.ssh/id_ed25519.pub` for commit
signing.

## The sealed-secrets key

`hosts/server01/secrets/sealed-secrets-key.yaml` holds **every** private key of
the sealed-secrets controller, and k3s applies it at boot. The matching public
certificate is committed as `kubernetes/cluster01/sealed-secrets/cert.pem`, and
`just seal` encrypts against that, offline.

Both copies are only complete because key renewal is off (`keyrenewperiod: "0"`
in `kubernetes/cluster01/sealed-secrets/application.yaml`). The controller would
otherwise mint a new key every 30 days that exists nowhere but the cluster, and
a reinstall would leave everything sealed since unreadable. The bootstrap canary
in `just bootstrap` only proves this file decrypts, not that it is current.

After any deliberate change to the controller's keys, export them all again and
refresh the certificate:

```sh
{
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: sealed-secrets\n---\n'
  kubectl -n sealed-secrets get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml |
    yq 'del(.items[].metadata.uid, .items[].metadata.resourceVersion, .items[].metadata.creationTimestamp, .items[].metadata.managedFields)'
} > "$XDG_RUNTIME_DIR/keys.yaml"
sops encrypt --filename-override hosts/server01/secrets/sealed-secrets-key.yaml \
  "$XDG_RUNTIME_DIR/keys.yaml" > hosts/server01/secrets/sealed-secrets-key.yaml
rm "$XDG_RUNTIME_DIR/keys.yaml"
kubeseal --controller-namespace sealed-secrets --controller-name sealed-secrets \
  --fetch-cert > kubernetes/cluster01/sealed-secrets/cert.pem
```

The other direction does not happen on its own. k3s reads the file only when it
starts, because it does not notice the target of the symlink NixOS places in its
manifests directory changing. So a key removed here stays in the cluster until
you delete it there too: `kubectl -n sealed-secrets delete secret <key>`, then
`kubectl -n sealed-secrets rollout restart deploy/sealed-secrets`.

## Rotating a host key

Taking a recipient out of `.sops.yaml` revokes nothing: the repository is
public, and every older ciphertext stays decryptable by whoever holds that key.
server01's SSH host key *is* its sops identity, so if an admin key that once
encrypted it may survive somewhere, replace it. From desktop01, in
`nix develop`:

```sh
ssh-keygen -t ed25519 -N '' -C server01 -f "$XDG_RUNTIME_DIR/hk"
ssh-to-age < "$XDG_RUNTIME_DIR/hk.pub"   # the new &server01 in .sops.yaml
sops encrypt --filename-override hosts/server01/secrets/ssh_host_ed25519_key \
  "$XDG_RUNTIME_DIR/hk" > hosts/server01/secrets/ssh_host_ed25519_key
cp "$XDG_RUNTIME_DIR/hk.pub" hosts/server01/secrets/ssh_host_ed25519_key.pub
sops updatekeys -y hosts/server01/secrets/sealed-secrets-key.yaml
sops rotate -i hosts/server01/secrets/sealed-secrets-key.yaml

ssh server01 'sudo install -m 600 /dev/stdin /etc/ssh/ssh_host_ed25519_key' < "$XDG_RUNTIME_DIR/hk"
ssh server01 'sudo install -m 644 /dev/stdin /etc/ssh/ssh_host_ed25519_key.pub' < "$XDG_RUNTIME_DIR/hk.pub"
ssh server01 'sudo systemctl restart sshd'
just switch                              # desktop01 now trusts the new committed .pub
just deploy server01                     # sops-nix now decrypts with the new identity
rm "$XDG_RUNTIME_DIR"/hk*
```

desktop01 trusts exactly the committed `ssh_host_ed25519_key.pub` of each server
(`programs.ssh.knownHosts` in `profiles/desktop.nix`), so between the sshd
restart and `just switch` ssh refuses server01 as a changed host.

Deploy promptly after swapping the key: until then, the next activation cannot
decrypt the sealed-secrets key, although the running cluster is unaffected.

## Blast radius

`hosts/server01/secrets/sealed-secrets-key.yaml` is the sealed-secrets
**controller private key**, sops-encrypted. It ships here because it is what
makes the cluster reinstallable -- but it means one compromise of the admin age
key unseals every `SealedSecret` in `kubernetes/`. Two consequences:

- The admin age key belongs on a hardware token or an offline backup, not just
  on a laptop.
- This repository is public. The confidentiality of every cluster secret rests
  entirely on that age key -- and on every admin key that ever had access, since
  history keeps their ciphertexts (see [Rotating a host key](#rotating-a-host-key)).

## Machine-local ssh addresses

`modules/home/ssh.nix` sets `Include config.local` at the top of the generated
`~/.ssh/config`. ssh takes the **first** value it obtains for each keyword, so
anything in `~/.ssh/config.local` overrides the committed blocks.

That file is where a host's real address goes, so that it stays out of the repo.
For `server01` it is no longer a secret: `derviloper.de` resolves to Cloudflare,
but `photos.derviloper.de` is "DNS only" and resolves to the box. What keeps
visitors from skipping Cloudflare for everything else is the `cloudflare-only`
middleware ([kubernetes.md](kubernetes.md#cloudflare-in-front)), not the address.

```sh
cat > ~/.ssh/config.local <<'EOT'
Host server01
  HostName <origin address>
EOT
chmod 600 ~/.ssh/config.local
```

`deploy-rs`, `scripts/get-kubeconfig.sh` and `just tunnel` all go through ssh,
so they pick this up automatically.

## server01

`hosts/server01/secrets/sops.yaml` holds:

- `storagebox/credentials` -- the SMB login for the Hetzner Storage Box, as a
  mount.cifs credentials file with one `username=` and one `password=` line. It
  belongs to a sub-account confined to the `server01` directory, not to the main
  account. The kernel keeps using the password it mounted with, so to rotate it,
  set a new one in the Hetzner Console, update it here, deploy, then run
  `sudo systemctl restart mnt-storagebox.mount` and restart `immich-server`.

## homelab

`hosts/homelab/secrets/sops.yaml` holds:

- `haos/mac` -- the Home Assistant VM's MAC, pinned so the router's DHCP
  reservation survives a rebuild and Home Assistant returns on the same address.
  `haos-provision` falls back to a libvirt-assigned MAC if this is unreadable,
  rather than refusing to create the VM.
- `tailscale/oauthSecret` -- wired to `services.tailscale.authKeyFile`, so a
  freshly installed homelab joins the tailnet without a manual `tailscale up`.
- `cloudflared/credentials` -- the Cloudflare Tunnel's credentials JSON, as
  written by `cloudflared tunnel create` (docs/homelab-haos.md). It carries the
  tunnel ID, so a recreated tunnel only needs the new JSON here and its DNS
  route re-pointed (`cloudflared tunnel route dns --overwrite-dns`).
- `influxdb2/{adminPassword,adminToken,homeassistantToken}` -- random values.
  The password and `homeassistantToken` are re-applied on every service start,
  so editing one here and deploying rotates it; `homeassistantToken` is also
  entered into Home Assistant (docs/homelab-haos.md), so update it there too.
  **`adminToken` cannot be rotated this way**: it only seeds the first
  `influx setup`, and provisioning authenticates with it, so changing it here
  afterwards makes `influxdb2.service` fail. To change it, create a new
  operator token in the InfluxDB UI, store that here, deploy, then delete the
  old one.
- `mqtt/password` -- the password of the `mqtt` user on Home Assistant's
  Mosquitto add-on, with which the touch display follows its presence sensor
  (docs/homelab-haos.md). The sensor logs in as that user too. After changing it
  there and here, deploy, then run `systemctl --user restart kiosk-presence` as
  `admin` on homelab.

### Replacing the Tailscale secret

Creating the client is console work:

1. In the Tailscale admin console, make sure the ACL has a `tag:homelab` entry
   under `tagOwners`. **It must exist before the first join** or `tailscale up`
   fails with a tag error.
1. Create an OAuth client with the `auth_keys` write scope, tagged `tag:homelab`.
1. `sops hosts/homelab/secrets/sops.yaml` and set `tailscale/oauthSecret` to the
   `tskey-client-...` secret.

An OAuth client secret is used rather than a plain auth key because auth keys
expire after at most 90 days -- a from-scratch rebuild would fail whenever the
committed one had lapsed.
