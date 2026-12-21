#!/usr/bin/env bash
# Render every Argo CD application under kubernetes/<cluster> the way Argo CD
# does, then validate the result against the Kubernetes and CRD schemas. Needs
# network access: upstream charts and schemas are downloaded.
set -euo pipefail

cluster="${1:-cluster01}"
cluster_dir="kubernetes/$cluster"
# Keep in step with services.k3s.package in hosts/server01/default.nix.
kubernetes_version=1.36.0
crd_schemas='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

render_dir=$(mktemp -d)
trap 'rm -rf "$render_dir"' EXIT
mkdir "$render_dir/values"

for app in "$cluster_dir"/*/application.yaml; do
  name=$(yq '.metadata.name' "$app")
  namespace=$(yq '.spec.destination.namespace' "$app")
  helm_args=(--namespace "$namespace" --kube-version "$kubernetes_version" --api-versions monitoring.coreos.com/v1)

  # A `ref: values` source only provides $values to the others.
  sources=$(yq -o=json -I=0 '(.spec.sources // [.spec.source])[] | select(has("ref") | not)' "$app")
  i=0
  while read -r source; do
    i=$((i + 1))
    out="$render_dir/$name-$i.yaml"
    chart=$(yq -p=json '.chart // ""' <<<"$source")
    if [[ -z $chart ]]; then
      helm template "$name" "$(yq -p=json '.path' <<<"$source")" "${helm_args[@]}" >"$out"
      continue
    fi
    args=(--repo "$(yq -p=json '.repoURL' <<<"$source")" --version "$(yq -p=json '.targetRevision' <<<"$source")")
    while read -r file; do
      [[ -n $file ]] && args+=(--values "${file#\$values/}")
    done < <(yq -p=json '(.helm.valueFiles // [])[]' <<<"$source")
    if [[ $(yq -p=json '.helm | has("valuesObject")' <<<"$source") == true ]]; then
      yq -p=json -o=yaml '.helm.valuesObject' <<<"$source" >"$render_dir/values/$name-$i.yaml"
      args+=(--values "$render_dir/values/$name-$i.yaml")
    fi
    helm template "$name" "$chart" "${args[@]}" "${helm_args[@]}" >"$out"
  done <<<"$sources"
done

# Anything else in encryptedData is a placeholder or, worse, a pasted plaintext.
unsealed=$(yq -N 'select(.kind == "SealedSecret") | .metadata.namespace + "/" + .metadata.name + ": " +
  ((.spec.encryptedData // {}) | to_entries | map(select(.value | test("^Ag") | not) | .key) | join(", "))' \
  "$render_dir"/*.yaml | grep -v ': $' || true)
if [[ -n $unsealed ]]; then
  echo "SealedSecret values that are not sealed (run \`just seal\`):" >&2
  echo "$unsealed" >&2
  exit 1
fi

# A route without the middleware answers anyone who connects to the origin
# directly. Immich is meant to; the Traefik dashboard's entrypoint is not exposed.
unfiltered=$(yq -N 'select(.kind == "IngressRoute" and (.spec.entryPoints // [] | join(",")) != "traefik") |
  (.metadata.namespace + "/" + .metadata.name) as $route | .spec.routes[] |
  select([.middlewares[]? | select(.name == "cloudflare-only" and .namespace == "traefik")] | length == 0) |
  $route + ": " + .match' "$render_dir"/*.yaml)
unfiltered=$(grep -v '^immich/immich-route: ' <<<"$unfiltered" || true)
if [[ -n $unfiltered ]]; then
  echo "IngressRoute rules without the cloudflare-only middleware (docs/kubernetes.md):" >&2
  echo "$unfiltered" >&2
  exit 1
fi

# CRDs shipped by upstream charts are theirs to validate, not this repo's.
kubeconform -strict -summary -skip CustomResourceDefinition \
  -kubernetes-version "$kubernetes_version" \
  -schema-location default -schema-location "$crd_schemas" \
  "$cluster_dir/applications.yaml" "$cluster_dir"/*/application.yaml "$render_dir"/*.yaml
