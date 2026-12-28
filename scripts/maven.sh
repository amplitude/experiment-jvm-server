#!/usr/bin/env bash
set -euo pipefail

artifact=experiment-jvm-server
if [[ "$1" == stage ]]; then
  current="$(sed -n 's/^version = "\([0-9.]*\)"$/\1/p' build.gradle.kts)"
  [[ -n "$current" && "$current" == "${VERSION:-$current}" ]]
  grep -Fxq "internal const val LIBRARY_VERSION = \"$current\"" src/main/kotlin/Experiment.kt
  VERSION="$current"
fi
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
base="$artifact-$VERSION"
files=("$base.jar" "$base-sources.jar" "$base-javadoc.jar" "$base.pom" "$base.module")

if [[ "$1" == stage ]]; then
  # Stage only the five Maven payloads. Gradle also emits checksums.
  mkdir ../unsigned
  for file in "${files[@]}"; do
    path="build/sdk-publisher/com/amplitude/$artifact/$VERSION/$file"
    [[ -f "$path" && -s "$path" && ! -L "$path" ]]
    cp "$path" ../unsigned/
  done
  cd ..
fi

if [[ "$1" == stage || "$1" == check ]]; then
  cd unsigned
  python3 -I - "$artifact" "$VERSION" "${files[@]}" <<'PY'
import hashlib, json, sys
from pathlib import Path
from xml.etree import ElementTree
from zipfile import ZipFile

artifact, version = sys.argv[1:3]
base = f'{artifact}-{version}'
hashes = {}
if {p.name for p in Path('.').iterdir()} != set(sys.argv[3:]):
    raise ValueError('Unexpected files in the Maven publication')
for name in sys.argv[3:]:
    path = Path(name)
    if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= 64 * 1024 * 1024:
        raise ValueError(f'Invalid payload {path}')
    if path.suffix == '.jar':
        with ZipFile(path) as archive:
            if not archive.namelist() or sum(i.file_size for i in archive.infolist()) > 256 * 1024 * 1024 or archive.testzip():
                raise ValueError(f'Invalid archive {path}')
        # Gradle publishes Dokka separately, outside the module variants.
        if path.name != base + '-javadoc.jar':
            hashes[path.name] = hashlib.sha256(path.read_bytes()).hexdigest()

pom = ElementTree.parse(base + '.pom').getroot()
if [e.text for e in pom.findall('{*}packaging')] not in ([], ['jar']):
    raise ValueError('Unexpected POM packaging')
for field, value in dict(groupId='com.amplitude', artifactId=artifact, version=version).items():
    if [e.text for e in pom.findall('{*}' + field)] != [value]:
        raise ValueError(f'Unexpected POM {field}')
module = json.loads(Path(base + '.module').read_bytes())
if [module['component'][k] for k in ('group', 'module', 'version')] != ['com.amplitude', artifact, version]:
    raise ValueError('Unexpected Gradle coordinates')
artifacts = [f for variant in module['variants'] for f in variant.get('files', [])]
if {f['name'] for f in artifacts} != set(hashes) or any(
        f['name'] != f['url'] or f['sha256'] != hashes[f['name']] for f in artifacts):
    raise ValueError('Gradle metadata does not match the staged files')
PY
  exit 0
fi

# The signing runner has no source checkout or Gradle invocation.
[[ "$1" == sign && "$MODE" == publish && "$GITHUB_RUN_ATTEMPT" == 1 ]]
[[ "$FINGERPRINT" =~ ^[A-Fa-f0-9]{40}$ && -n "$SIGNING_PASSWORD" ]]
export GNUPGHOME
GNUPGHOME="$(mktemp -d)"
trap 'rm -rf -- "$GNUPGHOME"' EXIT
printf '%s\n' "$SIGNING_KEY" | gpg --batch --import
mkdir signed
for file in "${files[@]}"; do
  [[ -f "unsigned/$file" && -s "unsigned/$file" && ! -L "unsigned/$file" ]]
  cp "unsigned/$file" signed/
  printf '%s\n' "$SIGNING_PASSWORD" | gpg --batch --pinentry-mode loopback --passphrase-fd 0 \
    --local-user "$FINGERPRINT" --armor --detach-sign "signed/$file"
  gpg --batch --status-fd 1 --verify "signed/$file.asc" "signed/$file" |
    awk -v key="$FINGERPRINT" '$2 == "VALIDSIG" && ($3 == toupper(key) || $NF == toupper(key)) { valid=1 } END { exit !valid }'
done
cd signed
sha256sum "${files[@]}" "${files[@]/%/.asc}" > SHA256SUMS
echo "digest=$(sha256sum SHA256SUMS | cut -d ' ' -f1)" >> "$GITHUB_OUTPUT"
