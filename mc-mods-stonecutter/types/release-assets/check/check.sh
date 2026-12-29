#!/usr/bin/env bash
set -euo pipefail

: "${ARTIFACTS_DIR:?}" "${LOADERS_FILE:?}" "${MC:?}" "${VERSION:?}"
PREFIX="${PREFIX:-}"
NAME_FORMAT="${NAME_FORMAT-}"
[[ -n "$NAME_FORMAT" ]] || NAME_FORMAT='{loader}-{mc}-{version}{deobf}.jar'
VARIANTS="${VARIANTS-,-deobf}"
WRITE_CHECKSUMS="${WRITE_CHECKSUMS:-true}"

fail() {
  echo "::error::$*"
  exit 1
}

[[ -d "$ARTIFACTS_DIR" ]] || fail "staging directory '$ARTIFACTS_DIR' does not exist"
[[ -f "$LOADERS_FILE" ]] || fail "metadata file '$LOADERS_FILE' does not exist"

mapfile -t LOADERS < <(jq -er '.loaders[]' "$LOADERS_FILE")
(( ${#LOADERS[@]} > 0 )) || fail "'$LOADERS_FILE' lists no loaders"

if [[ -z "$VARIANTS" ]]; then
  variants=("")
else
  IFS=',' read -r -a variants <<< "$VARIANTS"
fi

expected=()
for loader in "${LOADERS[@]}"; do
  for deobf in "${variants[@]}"; do
    name=$(sed \
      -e "s/{loader}/$loader/g" \
      -e "s/{mc}/$MC/g" \
      -e "s/{version}/$VERSION/g" \
      -e "s/{deobf}/$deobf/g" <<< "$NAME_FORMAT")
    expected+=("$PREFIX$name")
  done
done

missing=0
for name in "${expected[@]}"; do
  if [[ ! -f "$ARTIFACTS_DIR/$name" ]]; then
    echo "::error::missing $name"
    missing=1
  fi
done
(( missing == 0 )) || fail "the staged set is incomplete for $MC $VERSION"

shopt -s nullglob
staged=("$ARTIFACTS_DIR"/*.jar)
for path in "${staged[@]}"; do
  base="$(basename "$path")"
  wanted=false
  for name in "${expected[@]}"; do
    if [[ "$base" == "$name" ]]; then
      wanted=true
      break
    fi
  done
  [[ "$wanted" == true ]] || fail "$base does not belong to $MC $VERSION"
done
(( ${#staged[@]} == ${#expected[@]} )) ||
  fail "staged ${#staged[@]} jar(s), expected ${#expected[@]} for $MC $VERSION"

assets=()
if [[ "$WRITE_CHECKSUMS" == "true" ]]; then
  (
    cd "$ARTIFACTS_DIR"
    sha256sum "${expected[@]}" > SHA256SUMS.txt
  )
  assets+=("$(cd "$ARTIFACTS_DIR" && pwd)/SHA256SUMS.txt")
fi
for name in "${expected[@]}"; do
  assets+=("$(cd "$ARTIFACTS_DIR" && pwd)/$name")
done

{
  echo "count=${#expected[@]}"
  echo "assets<<ASSETS_EOF"
  printf '%s\n' "${assets[@]}"
  echo "ASSETS_EOF"
} >> "$GITHUB_OUTPUT"

echo "Verified ${#expected[@]} jar(s) for $MC $VERSION in $ARTIFACTS_DIR"
