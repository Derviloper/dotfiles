#!/usr/bin/env bash
# Seal a Kubernetes Secret so it can be committed. Opens an editor on a skeleton
# Secret, then encrypts it to the cluster's committed sealed-secrets certificate.
set -euo pipefail

cluster="${1:-cluster01}"
cert_file="kubernetes/$cluster/sealed-secrets/cert.pem"

err() {
  echo "❌ Error: $*" >&2
  exit 1
}

command -v kubeseal >/dev/null 2>&1 || err "kubeseal is not installed"
command -v yq >/dev/null 2>&1 || err "yq is not installed"
[[ -f $cert_file ]] || err "Certificate '$cert_file' not found."

# EDITOR is routinely unset in a non-login shell, where under `set -u` a bare
# $EDITOR would abort *after* the skeleton is written. Split on whitespace: on
# desktop01 this is `code --wait` (modules/home/vscode.nix), and an editor that
# returns before the file is saved would seal the untouched skeleton. VS Code
# also keeps hot-exit backups of unsaved buffers on disk; `EDITOR=vim just seal`
# leaves no plaintext behind.
read -r -a editor_cmd <<<"${EDITOR:-${VISUAL:-vi}}"

# tmpfs, so the plaintext never reaches a disk.
temp_dir=$(mktemp -d -p "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is unset}")
cleanup() {
  rm -rf "$temp_dir"
}
trap cleanup EXIT
temp_secret_file="$temp_dir/secret.yaml"
temp_sealed_file="$temp_dir/sealed-secret.yaml"

cat >"$temp_secret_file" <<'EOT'
apiVersion: v1
kind: Secret
metadata:
  name: foobar-secret
  namespace: foobar-namespace
data:
  foo: YmFy
EOT

# An unedited template seals cleanly into a valid SealedSecret holding nothing
# but the placeholder.
before=$(sha256sum <"$temp_secret_file")
"${editor_cmd[@]}" "$temp_secret_file"
if [[ $(sha256sum <"$temp_secret_file") == "$before" ]]; then
  err "Secret unchanged -- nothing sealed."
fi

kubeseal --cert "$cert_file" --format yaml <"$temp_secret_file" >"$temp_sealed_file" ||
  err "Failed to create sealed secret. Verify the certificate file."
# kubeseal emits `creationTimestamp: null`, which the SealedSecret schema in
# scripts/check-kubernetes.sh rejects and which means nothing anyway.
yq -i 'del(.. | select(has("creationTimestamp")).creationTimestamp)' "$temp_sealed_file"

echo "✅ Sealed Secret created successfully for $cluster!"
echo "===================================="
cat "$temp_sealed_file"
echo "===================================="
