# The k3s cluster (server01)

Single-node [k3s](https://k3s.io) with [Argo CD](https://argo-cd.readthedocs.io)
doing GitOps against this repository.

## Bootstrap chain

1. `hosts/server01/default.nix` enables k3s and delivers two manifests through
   `services.k3s.manifests`: the sops-decrypted sealed-secrets controller key,
   and `kubernetes/cluster01/applications.yaml`.
1. `services.k3s.autoDeployCharts.argocd` installs Argo CD itself.
1. `applications.yaml` is an app-of-apps that recurses through
   `kubernetes/cluster01/**/application.yaml` and takes over from there.

So the *first* Argo CD install comes from NixOS, and everything after is Argo CD
managing itself. Changing `applications.yaml` requires a NixOS deploy, not just
a git push.

## Access

Neither the API server nor the admin UIs are published. The API server's port
6443 is closed in the firewall, so kubectl goes through an SSH tunnel, and the
UIs through port-forwards on top of that:

```sh
just kubeconfig server01   # once; points at 127.0.0.1:6443
just tunnel server01       # leave running in another terminal

kubectl -n argocd port-forward svc/argocd-server 8080:80
kubectl -n traefik port-forward deploy/traefik 9000:9000
kubectl -n kubernetes-dashboard port-forward svc/kubernetes-dashboard-kong-proxy 8443:443
```

The Kubernetes Dashboard needs a token. Mint a short-lived one:

```sh
kubectl -n kubernetes-dashboard create token dashboard-admin --duration=1h
```

There is deliberately no long-lived token Secret: a
`kubernetes.io/service-account-token` bound to `cluster-admin` never expires and
cannot be revoked without deleting the ServiceAccount.

## Cloudflare in front

Every public hostname is proxied by Cloudflare, and Traefik's `web` and
`websecure` entrypoints refuse any connection that does not come from
Cloudflare's edge (the `cloudflare-only` middleware in
`kubernetes/cluster01/traefik/values.yaml`). So:

- A new hostname must be created **proxied** (orange cloud). "DNS only" sends
  visitors straight to the origin, where they get a 403.
- Cloudflare's ranges change rarely, but they do change; refresh the list from
  [cloudflare.com/ips](https://www.cloudflare.com/ips/) when they announce it.
  It is the same list that decides whose `X-Forwarded-For` Traefik trusts.

## n8n

Published at `n8n.derviloper.de` behind its own login. Webhooks have to be
reachable from outside anyway, so it does not follow the port-forward rule above.

- The owner account comes from the `n8n` SealedSecret
  (`N8N_INSTANCE_OWNER_MANAGED_BY_ENV`), not n8n's setup screen, which hands the
  instance to whoever opens it first. The flip side: the owner password can only
  be changed by resealing -- see `kubernetes/cluster01/n8n/values.yaml`.
- Turn on two-factor for the owner in the UI after the first login. Enforcing it
  is a paid feature, so nothing does it for you.
- Workflows and credentials live only in the CNPG cluster, which has no backups
  configured. Credentials are also encrypted with the sealed `encryption-key`;
  without it a database restore is useless, so keep it outside this cluster too.

## Ports that are not HTTP

Two apps are not reached through Traefik, and both need a matching hole in
`networking.firewall` in `hosts/server01/default.nix` -- a NixOS deploy, not a
git push:

- `minecraft` -- TCP 25565, exposed the ordinary way with a `LoadBalancer`
  Service served by k3s' klipper. Whitelisted: to let someone in, add their
  name to `minecraftServer.whitelist` in its `values.yaml` and push. Names added
  in-game are dropped on the next restart.
- `asterisk` -- UDP 5160 plus the RTP range 10000-10099, exposed with
  `hostNetwork: true` because a Service cannot express a port range. See
  [pbx.md](pbx.md).

Forgetting the deploy is the usual reason a new port "doesn't work" while the
pod looks perfectly healthy.

## Secrets

Cluster secrets are [SealedSecrets](https://github.com/bitnami-labs/sealed-secrets):
asymmetrically encrypted to the controller, safe to commit. Create one with:

```sh
just seal
```

which needs `local/server01/sealed-secrets-certificate.pem` (gitignored -- pull
it with `just fetch-cert`).

## Upgrading charts

Chart versions are pinned in each `application.yaml` and updated by Renovate.
Two rules learned the hard way:

- Bump one chart at a time and let it sync before the next.
- **Never** bump `sealed-secrets` and `traefik` in the same sync. If sealing
  breaks you lose the Cloudflare API token, and ACME goes with it. Renovate
  opens neither PR until you approve it on its Dependency Dashboard issue.

## Pausing GitOps

Before any disruptive change to the node:

```sh
argocd app set applications --sync-policy none
```

`prune: true` and `selfHeal: true` are on, so Argo CD reconciling against a
moving target during a migration can delete live workloads.
