#!/usr/bin/env bash
# Build and embed native engines, helpers and their notices.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="$ROOT/build/engines/kagari"
KAWARI="$ROOT/build/engines/kawari"
DEBESO="$ROOT/build/engines/debeso"
RISHU="$ROOT/build/engines/rishu"
ADDITIONAL="$ROOT/build/engines/additional"
mkdir -p "$OUTPUT"
fingerprint="$(python3 - "$ROOT/engines" <<'PY'
from pathlib import Path
import hashlib, json, sys
root = Path(sys.argv[1])
h = hashlib.sha256()
h.update(json.dumps(json.loads((root / 'PINNED_UPSTREAM.json').read_text())['kagari_shiori'], sort_keys=True).encode())
for path in sorted((root / 'kagari').rglob('*')):
    if path.is_file() and path.suffix in {'.sh', '.json', '.patch', '.cpp', '.c', '.h', '.hpp', '.py'}:
        h.update(str(path.relative_to(root)).encode())
        h.update(path.read_bytes())
print(h.hexdigest())
PY
)"
previous="$(cat "$OUTPUT/.build-inputs" 2>/dev/null || true)"
if [[ "$fingerprint" != "$previous" || ! -f "$OUTPUT/libkagari.dylib" || ! -f "$OUTPUT/liblua.5.4.dylib" ]]; then
  OURIN_KAGARI_UNIVERSAL=1 bash "$ROOT/engines/kagari/build.sh"
  printf '%s\n' "$fingerprint" > "$OUTPUT/.build-inputs"
fi
debeso_fingerprint="$(python3 - "$ROOT/engines/debeso" <<'PY'
from pathlib import Path
import hashlib, sys
root = Path(sys.argv[1])
h = hashlib.sha256()
for path in sorted(root.rglob('*')):
    if path.is_file() and path.suffix in {'.cpp', '.c', '.h', '.py', '.json'}:
        h.update(str(path.relative_to(root)).encode())
        h.update(path.read_bytes())
print(h.hexdigest())
PY
)"
debeso_previous="$(cat "$DEBESO/.build-inputs" 2>/dev/null || true)"
if [[ "$debeso_fingerprint" != "$debeso_previous" || ! -x "$DEBESO/ourin-debeso" || ! -f "$DEBESO/NOTICE.sqlite2-public-domain.txt" ]]; then
  python3 "$ROOT/engines/debeso/build.py" --output "$DEBESO"
  printf '%s\n' "$debeso_fingerprint" > "$DEBESO/.build-inputs"
fi
rishu_fingerprint="$(
  {
    /usr/bin/shasum -a 256 "$ROOT/engines/rishu/build.py" "$ROOT/engines/rishu/src/launcher.cpp"
    /usr/bin/xcrun --sdk macosx --show-sdk-path
    /usr/bin/perl -e 'print $^V'
  } | /usr/bin/shasum -a 256 | cut -d' ' -f1
)"
rishu_previous="$(cat "$RISHU/.build-inputs" 2>/dev/null || true)"
if [[ "$rishu_fingerprint" != "$rishu_previous" || ! -x "$RISHU/ourin-rishu" ]]; then
  python3 "$ROOT/engines/rishu/build.py" --output "$RISHU"
  printf '%s\n' "$rishu_fingerprint" > "$RISHU/.build-inputs"
fi
# These independent ports use their own sources and build cache.
additional_fingerprint="$(python3 - "$ROOT/engines" <<'PY'
from pathlib import Path
import hashlib, json, sys
root = Path(sys.argv[1])
h = hashlib.sha256()
h.update(json.dumps(json.loads((root / 'PINNED_UPSTREAM.json').read_text())['utatane_modules'], sort_keys=True).encode())
for path in sorted((root / 'additional').iterdir()):
    if path.suffix in {'.sh', '.patch'}:
        h.update(path.name.encode())
        h.update(path.read_bytes())
print(h.hexdigest())
PY
)"
additional_previous="$(cat "$ADDITIONAL/.build-inputs" 2>/dev/null || true)"
needs_additional_build=0
if [[ "$additional_fingerprint" != "$additional_previous" || ! -f "$ADDITIONAL/LICENSE-utatane-modules.txt" ]]; then
  needs_additional_build=1
fi
additional_libraries=()
for product in akari ese-shiori niseshiori shino hisui yuhna misaka; do
  library="$ADDITIONAL/lib$product.dylib"
  additional_libraries+=("$library")
  if [[ ! -f "$library" || ! -f "$library.plist" ]]; then needs_additional_build=1; fi
done
if [[ "$needs_additional_build" == 1 ]]; then
  bash "$ROOT/engines/additional/build.sh" "$ADDITIONAL"
  printf '%s\n' "$additional_fingerprint" > "$ADDITIONAL/.build-inputs"
fi
# KAWARI is embedded in the app (Frameworks) and is also packaged as a plugin by
# package-native.py. Both use the same pinned build output.
kawari_fingerprint="$(python3 - "$ROOT/engines" <<'PY'
from pathlib import Path
import hashlib, json, sys
root = Path(sys.argv[1])
h = hashlib.sha256()
h.update(json.dumps(json.loads((root / 'PINNED_UPSTREAM.json').read_text())['kawari'], sort_keys=True).encode())
for path in sorted((root / 'kawari').rglob('*')):
    if path.is_file() and path.suffix in {'.sh', '.json', '.patch', '.cpp', '.c', '.h', '.hpp', '.py'}:
        h.update(str(path.relative_to(root)).encode())
        h.update(path.read_bytes())
print(h.hexdigest())
PY
)"
kawari_previous="$(cat "$KAWARI/.build-inputs" 2>/dev/null || true)"
if [[ "$kawari_fingerprint" != "$kawari_previous" || ! -f "$KAWARI/libkawari_shiori.dylib" || ! -f "$KAWARI/libkawari_shiori.dylib.plist" ]]; then
  bash "$ROOT/engines/kawari/build.sh" "$KAWARI"
  printf '%s\n' "$kawari_fingerprint" > "$KAWARI/.build-inputs"
fi
embedded_libraries=()
for library in "$OUTPUT/"*.dylib "$KAWARI/libkawari_shiori.dylib" "${additional_libraries[@]}"; do
  # Per-architecture intermediates are not embedded; only the Universal2 dylibs are.
  case "$library" in *.arm64.dylib|*.x86_64.dylib) continue ;; esac
  embedded_libraries+=("$library")
done
for library in "${embedded_libraries[@]}"; do
  engine_architectures="$(lipo -archs "$library")"
  for required_architecture in arm64 x86_64; do
    case " $engine_architectures " in
      *" $required_architecture "*) ;;
      *) printf 'Missing %s in %s\n' "$required_architecture" "$library" >&2; exit 1 ;;
    esac
  done
done
if [[ -z "${TARGET_BUILD_DIR:-}" || -z "${CONTENTS_FOLDER_PATH:-}" ]]; then
  echo "Native engines built; no Xcode destination supplied."
  exit 0
fi
DEST="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Frameworks"
NOTICES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/EngineLicenses"
METADATA="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/EngineMetadata"
HELPERS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
mkdir -p "$DEST" "$NOTICES" "$METADATA" "$HELPERS"
for library in "${embedded_libraries[@]}"; do
  cp "$library" "$DEST/"
  if [[ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]]; then
    codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$DEST/$(basename "$library")"
  fi
done
for metadata in "$OUTPUT/"*.plist "$KAWARI/libkawari_shiori.dylib.plist"; do
  cp "$metadata" "$METADATA/"
  # Remove only obsolete sidecars created by this phase in prior local builds.
  rm -f "$DEST/$(basename "$metadata")"
done
for library in "${additional_libraries[@]}"; do
  cp "$library.plist" "$METADATA/"
  rm -f "$DEST/$(basename "$library").plist"
done
cp "$OUTPUT/"LICENSE* "$NOTICES/"
cp "$KAWARI/"LICENSE* "$NOTICES/"
cp "$ADDITIONAL/"LICENSE* "$NOTICES/"
cp "$ROOT/engines/PINNED_UPSTREAM.json" "$NOTICES/"
cp "$OUTPUT/DEPENDENCIES.json" "$OUTPUT/MODULE_DEPENDENCIES.json" "$NOTICES/"
cp "$DEBESO/ourin-debeso" "$HELPERS/"
cp "$RISHU/ourin-rishu" "$HELPERS/"
cp "$DEBESO/NOTICE.sqlite2-public-domain.txt" "$NOTICES/"
cp "$DEBESO/UPSTREAM.json" "$NOTICES/debeso-UPSTREAM.json"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]]; then
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$HELPERS/ourin-debeso"
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$HELPERS/ourin-rishu"
fi
