#!/usr/bin/env bash
# Prefetch an image's dependencies with Hermeto (ADR-003 §2):
#   scripts/prefetch.sh images/<name> <context-dir>
#
# Expects <context-dir>/src from scripts/fetch-source.sh. Leaves, next to it:
#   hermeto-output/   the dependencies and bom.json (the dependency SBOM)
#   hermeto.env       environment the Containerfile sources before building
# This is the only step of the build that uses the network.
set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
# Where the Containerfile copies hermeto-output/ to inside the build stage.
IN_BUILD_DIR=/tmp/hermeto-output

DIR=${1:?usage: prefetch.sh images/<name> <context-dir>}
CTX=${2:?usage: prefetch.sh images/<name> <context-dir>}
DIR=${DIR%/}

die() {
  echo "prefetch: $*" >&2
  exit 1
}

[ -d "$CTX/src/.git" ] || die "$CTX/src is not a git checkout; run scripts/fetch-source.sh first (Hermeto needs .git)"
CTX=$(cd "$CTX" && pwd)

PREFETCH=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.build.prefetch // ""' <"$DIR/image.yaml") || die "could not read $DIR/image.yaml"
[ -n "$PREFETCH" ] || die "$DIR/image.yaml has no build.prefetch"

hermeto() { "$ENGINE" run --rm -v "$CTX:$CTX" -w "$CTX" "$HERMETO_IMAGE" "$@"; }

# Hermeto 0.64.0's cargo fetcher (and its main branch, read 2026-12-04) fails
# on a package whose version is inherited from its workspace
# (`version.workspace = true` under [package], as Vector's root Cargo.toml
# has): it puts the table {workspace = true} into the SBOM's purl and stops
# with "Invalid purl" (seen in CI, 2026-12-04, story L.1). Cargo reads that
# line as the version under [workspace.package] in the same file. So, for the
# prefetch only, that line is written out as that version, and the file is put
# back byte for byte before anything is built: the build compiles upstream's
# file, and the crates fetched are the same. Remove when Hermeto reads
# workspace versions (ADR-003 decision 11).
inherited=()
restore_manifests() {
  local m
  for m in ${inherited[@]+"${inherited[@]}"}; do
    mv -f "$m.prefetch-orig" "$m"
  done
}
trap restore_manifests EXIT
for p in $(printf '%s' "$PREFETCH" | jq -r '[.] | flatten | .[] | select(.type == "cargo") | .path // "."'); do
  m="$CTX/src/$p/Cargo.toml"
  [ -f "$m" ] || continue
  # The line in [package], and the version in [workspace.package], of the same file.
  awk '/^\[/ { s = $0 } s == "[package]" && /^version\.workspace[[:space:]]*=[[:space:]]*true[[:space:]]*$/ { f = 1 } END { exit f ? 0 : 1 }' "$m" || continue
  v=$(awk '/^\[/ { s = $0; next } s == "[workspace.package]" && /^version[[:space:]]*=/ { gsub(/^version[[:space:]]*=[[:space:]]*"|"[[:space:]]*$/, ""); print; exit }' "$m")
  [ -n "$v" ] || die "$p/Cargo.toml inherits its version from a workspace whose version is not in the same file; Hermeto cannot read that"
  cp -p "$m" "$m.prefetch-orig"
  inherited+=("$m")
  awk -v v="$v" '/^\[/ { s = $0 } s == "[package]" && /^version\.workspace[[:space:]]*=[[:space:]]*true[[:space:]]*$/ { print "version = \"" v "\""; next } { print }' "$m.prefetch-orig" >"$m"
  echo "prefetch: $p/Cargo.toml: version.workspace = true read as \"$v\" for Hermeto only; restored after the prefetch" >&2
done

# SPDX, to match the image SBOM (ADR-008 §1). Hermeto's default is CycloneDX.
hermeto fetch-deps --source ./src --output ./hermeto-output --sbom-output-type spdx "$PREFETCH"
restore_manifests
inherited=()
trap - EXIT
hermeto generate-env ./hermeto-output -o ./hermeto.env --for-output-dir "$IN_BUILD_DIR"
hermeto inject-files ./hermeto-output --for-output-dir "$IN_BUILD_DIR"

[ -s "$CTX/hermeto-output/bom.json" ] || die "Hermeto produced no dependency SBOM (hermeto-output/bom.json)"

# Everything prefetched must be readable by whoever runs the build. Hermeto
# keeps each file's mode as its package had it, and some Rust crates carry
# files only their owner may read (0640). Hermeto runs as root in its
# container, so on a CI runner those files could not be read when the build
# context is sent, and the build saw them empty (seen 2026-11-29: cargo
# refused the vendored crates, "the listed checksum ... has changed").
# Changed from inside a container, because the files may belong to root.
"$ENGINE" run --rm -v "$CTX:$CTX" --entrypoint chmod "$HERMETO_IMAGE" -R a+rX "$CTX/hermeto-output" ||
  die "could not make the prefetched dependencies readable"

# The build context must not carry git history.
rm -rf "$CTX/src/.git"
echo "prefetch: dependencies and SBOM in $CTX/hermeto-output" >&2
