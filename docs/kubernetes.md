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

Neither the API server nor any admin UI is published. The API server's port
6443 is closed in the firewall, so kubectl goes through an SSH tunnel, and the
UIs through port-forwards on top of that:

```sh
just kubeconfig server01   # once; points at 127.0.0.1:6443
just tunnel server01       # leave running in another terminal

kubectl -n argocd port-forward svc/argocd-server 8080:80
kubectl -n kube-prometheus-stack port-forward svc/kube-prometheus-stack-grafana 3000:80
kubectl -n traefik port-forward deploy/traefik 9000:8080   # /dashboard/
```

For browsing the cluster, `k9s` is in the devShell. Argo CD's and Grafana's own
logins are password-only, which is why neither gets a public route.

Argo CD has no webhook, so it notices a push by polling the repository, within
about three minutes.

## Cloudflare in front

Every public hostname except `photos` (see [Immich](#immich)) is proxied by
Cloudflare, and its route refuses any connection that does not come from
Cloudflare's edge, through the `cloudflare-only` middleware in
`kubernetes/cluster01/traefik/values.yaml`. The `photos` record makes the origin IP
public, so that middleware is all that keeps visitors from skipping Cloudflare. So:

- A new hostname must be created **proxied** (orange cloud). "DNS only" sends
  visitors straight to the origin, where they get a 403.
- A new IngressRoute must name the middleware in every rule. `just check-k8s` and
  CI fail if one does not.
- Cloudflare's ranges change rarely, but they do change; refresh the list from
  [cloudflare.com/ips](https://www.cloudflare.com/ips/) when they announce it.
  It is the same list that decides whose `X-Forwarded-For` Traefik trusts.

## Monitoring

kube-prometheus-stack scrapes everything that declares a ServiceMonitor or
PodMonitor and keeps 15 days on a PVC. Loki keeps 31 days of pod, node and event
logs. Alerting rules are evaluated, but there is no Alertmanager yet, so nothing
notifies anyone: firing alerts only show in Grafana under Alerting.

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

## Immich

Published at `photos.derviloper.de` behind its own login. The state is split:

| What | Where |
| --- | --- |
| Originals, transcoded videos, profile pictures, nightly database dumps | Hetzner Storage Box, `/mnt/storagebox/immich` on the node |
| Thumbnails and previews | `immich-thumbs` PVC on the SSD |
| Database | its own CNPG cluster, `immich-cluster`, on the SSD |

- NixOS mounts the box (`hosts/server01/default.nix`), so changing the mount is a
  deploy, not a git push. Restart `immich-server` afterwards: a running pod keeps
  the old mount.
- The server pod stuck in `ContainerCreating` over a failed `hostPath` type check
  means the box is not mounted. `/mnt/storagebox/immich` was created by hand, on
  the box, exactly so that Immich cannot start without it and fill the SSD.
- **The box holds the only copy of the originals.** Nothing backs it up yet. The
  database dumps are on it too, so losing server01 is recoverable and losing the
  box is not.
- Everything set under Administration > Settings lives in the database, except the
  external domain, which the chart sets.

### First start and restore

`setupMode` in `kubernetes/cluster01/immich/values.yaml` exists because the first
visitor to an empty instance becomes its admin. While it is `true`, sign-up is open
and there is no public route, so go through a port-forward:

```sh
kubectl -n immich port-forward svc/immich-server 2283:2283   # http://127.0.0.1:2283
```

Sign up, then push `setupMode: false`. After a reinstall of server01 the database
is empty again but the box is not: push `setupMode: true`, choose "Restore from
backup" on the welcome screen and pick the newest dump. The thumbnails are gone, so
run the missing thumbnail job under Administration > Job Queues.

### Why `photos` is "DNS only"

Cloudflare's proxy rejects any request over 100 MB, and Immich's apps send each file
as one request, so longer videos would fail. The `photos` record therefore points
straight at server01, and its route goes without the `cloudflare-only` middleware.
The price is that the record publishes the origin IP and that nothing stands in
front of Immich's login, so every account needs a strong password or a passkey.

The server has accepted chunked uploads since v4.0.0, but the apps do not use them
yet. Once they do, set the record back to proxied, add the middleware to
`kubernetes/cluster01/immich/templates/ingressroute.yaml` and drop the exception in
`scripts/check-kubernetes.sh`. The origin IP stays known, though: DNS history
services keep it.

### Upgrading VectorChord

Bumping `database.vchord.tag` also updates the extension, but not the indexes built
with it. Reindex once the database pod is back:

```sh
kubectl -n immich exec immich-cluster-1 -c postgres -- psql -d immich \
  -c 'REINDEX INDEX face_index' -c 'REINDEX INDEX clip_index'
```

A new PostgreSQL major means bumping `database.tag` and the suffix of
`database.vchord.tag` together.

## Ports that are not HTTP

`asterisk` is not reached through Traefik: UDP 5160 plus the RTP range
10000-10099, exposed with `hostNetwork: true` because a Service cannot express a
port range ([pbx.md](pbx.md)). It needs a matching hole in `networking.firewall`
in `hosts/server01/default.nix` -- a NixOS deploy, not a git push.

Forgetting the deploy is the usual reason a new port "doesn't work" while the
pod looks perfectly healthy.

## Secrets

Cluster secrets are [SealedSecrets](https://github.com/bitnami-labs/sealed-secrets):
asymmetrically encrypted to the controller, safe to commit. Create one with:

```sh
just seal
```

which seals offline against the controller's public certificate, committed as
`kubernetes/cluster01/sealed-secrets/cert.pem`. Key renewal is off, so that
certificate and the backed-up private key stay valid; see
[secrets.md](secrets.md#the-sealed-secrets-key).

## Upgrading charts

Chart versions are pinned in each `application.yaml` and updated by Renovate.
Two rules learned the hard way:

- Bump one chart at a time and let it sync before the next.
- **Never** bump `sealed-secrets` and `traefik` in the same sync. If sealing
  breaks you lose the Cloudflare API token, and ACME goes with it. Renovate
  opens neither PR until you approve it on its Dependency Dashboard issue.
- `argo-cd` is also installed by NixOS at bootstrap, at the version in its
  `application.yaml`, so its PR fails the server01 build until the chart hash in
  `hosts/server01/default.nix` is refreshed (the comment there says how).

`just check-k8s` renders every app the way Argo CD does and validates the result
against the Kubernetes and CRD schemas; CI runs it on every push.

## Pausing GitOps

Before any disruptive change to the node, stop the application controller:

```sh
kubectl -n argocd scale statefulset argocd-application-controller --replicas=0   # pause
kubectl -n argocd scale statefulset argocd-application-controller --replicas=1   # resume
```

Every child app has `prune: true` and `selfHeal: true`, so Argo CD reconciling
against a moving target during a migration can delete live workloads. Turning off
auto-sync on the root app alone pauses nothing: each child app keeps its own
policy, and k3s re-applies `applications.yaml` whenever it restarts.

## Removing an app

The root app does not prune (`kubernetes/cluster01/applications.yaml`): pruning
an Application cascades through its finalizer to every PVC it owns. Deleting an
`application.yaml` therefore orphans the app instead of deleting it. Finish the
job deliberately:

```sh
kubectl -n argocd delete application <name>
```

The PVCs of n8n and Traefik, Immich's thumbnails, and both CNPG `Cluster`s carry
`argocd.argoproj.io/sync-options: Prune=false,Delete=false` and survive even
that; delete them by hand if you really mean it.

## Upgrading k3s

`services.k3s.package` is pinned to one minor in `hosts/server01/default.nix`.
k3s cannot be downgraded once a newer minor has migrated the datastore, and a
deploy-rs rollback, or booting an older generation, would do exactly that. So a
minor bump is its own deploy, done like this:

```sh
# k3s stopped, so copying the SQLite datastore is consistent.
ssh server01 'sudo systemctl stop k3s && sudo install -d -m 700 /var/backup/k3s &&
  sudo cp -a /var/lib/rancher/k3s/server/{db,token,cred} /var/backup/k3s/ &&
  sudo systemctl start k3s'
nix run .#deploy -- .#server01 --magic-rollback false --auto-rollback false
```

If the new version misbehaves, fix forward. Restoring the snapshot together with
the old package is the last resort, and it loses everything since the snapshot.
Kubernetes supports one minor per step, so skipping a minor takes two such deploys.

`helm-install-argocd` in kube-system runs again whenever its Job changes: when
the bootstrap values change, or when a k3s release ships a new klipper-helm
image, which not every release does. A new bootstrap chart alone does not
trigger it, because k3s serves it from the same `static/charts/argocd.tgz`. To
run it on purpose, `kubectl -n kube-system delete job helm-install-argocd`.
The job upgrades Argo CD to the bootstrap values, which are nearly empty, and
restarts its pods. Argo CD then syncs its own app back to git within a minute,
so the brief reset needs no action.
