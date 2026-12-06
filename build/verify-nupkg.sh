#!/usr/bin/env bash
set -euo pipefail

PACKAGE_DIR="${1:-./nupkg}"

# CI target aliases:
#   linux-aarch -> linux-arm64
#   mac-aarch   -> osx-arm64
#
# These are the four mandatory package targets. osx-x64 remains supported when present, but the
# packaging gate does not require Intel macOS.
REQUIRED_RIDS=(win-x64 linux-x64 linux-arm64 osx-arm64)
TARGET_FRAMEWORKS=(net10.0 net11.0)

fail() {
  echo "::error::$*"
  exit 1
}

single_package() {
  local pattern="$1"
  local matches count
  matches=$(find "$PACKAGE_DIR" -maxdepth 1 -type f -name "$pattern" -print)
  count=$(printf '%s\n' "$matches" | awk 'NF { count++ } END { print count + 0 }')
  if [[ "$count" -ne 1 ]]; then
    fail "Expected exactly one $pattern in $PACKAGE_DIR, found $count"
  fi
  printf '%s\n' "$matches" | awk 'NF { print; exit }'
}

requires_path() {
  local contents="$1"
  local path="$2"
  if ! grep -Fxq "$path" <<< "$contents"; then
    fail "Missing required package path: $path"
  fi
}

native_files() {
  case "$1" in
    win-x64)
      echo "saucer.dll saucer-bindings.dll saucer-bindings-desktop.dll WebView2Loader.dll"
      ;;
    linux-x64 | linux-arm64)
      echo "libsaucer.so libsaucer-bindings.so libsaucer-bindings-desktop.so libryn-pty.so libryn-sidecar.so"
      ;;
    osx-arm64)
      echo "libsaucer.dylib libsaucer-bindings.dylib libsaucer-bindings-desktop.dylib libryn-pty.dylib libryn-sidecar.dylib"
      ;;
    *)
      fail "Unsupported package target: $1"
      ;;
  esac
}

[[ -d "$PACKAGE_DIR" ]] || fail "Package directory does not exist: $PACKAGE_DIR"

interop_package=$(single_package "Ryn.Interop.[0-9]*.nupkg")
interop_contents=$(unzip -Z1 "$interop_package")

echo "== Native package targets =="
for rid in "${REQUIRED_RIDS[@]}"; do
  for file in $(native_files "$rid"); do
    requires_path "$interop_contents" "runtimes/${rid}/native/${file}"
  done
  echo "  OK: $rid"
done

echo "== Managed target frameworks =="
packages=(Ryn.Core Ryn.Callbacks Ryn.Ipc Ryn.Interop Ryn.Plugins.Clipboard)
for package_id in "${packages[@]}"; do
  package=$(single_package "${package_id}.[0-9]*.nupkg")
  contents=$(unzip -Z1 "$package")
  for target_framework in "${TARGET_FRAMEWORKS[@]}"; do
    requires_path "$contents" "lib/${target_framework}/${package_id}.dll"
  done
  echo "  OK: $package_id -> ${TARGET_FRAMEWORKS[*]}"
done

echo "== Metapackage dependencies =="
metapackage=$(single_package "Ryn.[0-9]*.nupkg")
nuspec=$(unzip -p "$metapackage" Ryn.nuspec)
for dependency in Ryn.Core Ryn.Callbacks Ryn.Ipc Ryn.Interop; do
  if ! grep -q "dependency id=\"$dependency\"" <<< "$nuspec"; then
    fail "Ryn metapackage is missing dependency $dependency"
  fi
  echo "  OK: Ryn -> $dependency"
done

echo "== Source generators =="
verify_generator_once() {
  local package="$1"
  local generator="$2"
  local contents count
  contents=$(unzip -Z1 "$package")
  count=$(grep -cFx "analyzers/dotnet/cs/${generator}.dll" <<< "$contents" || true)
  if [[ "$count" -ne 1 ]]; then
    fail "$(basename "$package") must contain exactly one ${generator}.dll analyzer; found $count"
  fi
  echo "  OK: $(basename "$package") -> $generator"
}

verify_generator_once "$(single_package 'Ryn.Ipc.[0-9]*.nupkg')" "Ryn.Ipc.Generator"
verify_generator_once "$(single_package 'Ryn.Callbacks.[0-9]*.nupkg')" "Ryn.Callbacks.Generator"
if unzip -Z1 "$metapackage" | grep -Eq 'Ryn\.(Ipc|Callbacks)\.Generator'; then
  fail "The Ryn metapackage must not embed either source generator"
fi
echo "  OK: Ryn metapackage contains no generator copies"

echo "== Symbol packages =="
shopt -s nullglob
snupkgs=("$PACKAGE_DIR"/*.snupkg)
[[ ${#snupkgs[@]} -gt 0 ]] || fail "No .snupkg files were produced"
for symbol_package in "${snupkgs[@]}"; do
  if ! unzip -Z1 "$symbol_package" | grep -q '\.pdb$'; then
    fail "$(basename "$symbol_package") contains no .pdb"
  fi
done
echo "  OK: ${#snupkgs[@]} symbol packages contain symbols"

echo "== Package verification passed =="
