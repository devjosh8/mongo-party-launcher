#!/usr/bin/env bash
# Baut den Mongo-Party-Launcher für Linux und Windows (Ergebnis in build/).
#
#   tools/build_launcher.sh --public-key DATEI --launcher-key DATEI
#
# --public-key:   ÖFFENTLICHER Prüfschlüssel (PEM) der Spiel-Releases.
# --launcher-key: ÖFFENTLICHER Prüfschlüssel (PEM) der Launcher-Releases (Selbst-Update).
# Zwei verschiedene Schlüssel: Der private Schlüssel des Spiels bleibt im Spiel-Repo. Der
# Launcher nimmt jedes Update nur an, wenn es mit dem passenden privaten Schlüssel signiert ist.
# Godot 4.7.2 kommt aus $GODOT (Standard: godot). Veröffentlicht wird der Launcher vom
# GitHub-Workflow (.github/workflows/release.yml), der genau dieses Skript aufruft.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GODOT_VERSION_NEEDED="4.7.2"
GODOT="${GODOT:-godot}"

die() { echo "FEHLER: $*" >&2; exit 1; }

PUBLIC_KEY_FILE=""
LAUNCHER_KEY_FILE=""
while [ $# -gt 0 ]; do
	case "$1" in
		--public-key) PUBLIC_KEY_FILE="$(realpath -m "${2:?--public-key braucht eine Datei}")"; shift ;;
		--launcher-key) LAUNCHER_KEY_FILE="$(realpath -m "${2:?--launcher-key braucht eine Datei}")"; shift ;;
		-h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}"; exit 0 ;;
		*) die "Unbekannter Schalter: $1 (Hilfe: tools/build_launcher.sh --help)" ;;
	esac
	shift
done
[ -n "$PUBLIC_KEY_FILE" ] || die "--public-key DATEI fehlt (Hilfe: tools/build_launcher.sh --help)"
[ -n "$LAUNCHER_KEY_FILE" ] || die "--launcher-key DATEI fehlt (Hilfe: tools/build_launcher.sh --help)"
cd "$ROOT"

command -v python3 >/dev/null || die "python3 wird gebraucht."
command -v openssl >/dev/null || die "openssl wird gebraucht."
command -v "$GODOT" >/dev/null 2>&1 || die "Godot nicht gefunden ($GODOT). Umgebungsvariable GODOT setzen."
GODOT_FOUND="$("$GODOT" --version 2>/dev/null | tail -n 1)"
[[ "$GODOT_FOUND" == "$GODOT_VERSION_NEEDED".* ]] || die "Godot $GODOT_VERSION_NEEDED nötig, gefunden: $GODOT_FOUND"
helper() { python3 "$ROOT/tools/launcher_helper.py" "$@"; }

OUT="$ROOT/build"
SRC="$OUT/src"
mkdir -p "$OUT" && touch "$OUT/.gdignore"
# Schlüssel zuerst prüfen, dann erst bauen. Ein privater Schlüssel wird hier abgelehnt.
# (Neues OpenSSL nimmt mit -pubin auch private Schlüssel an, daher die Prüfung mit grep.)
take_key() {  # take_key QUELLE ZIEL
	{ ! grep -q "PRIVATE KEY" "$1" && openssl pkey -pubin -in "$1" -out "$2.tmp" 2>/dev/null; } \
		|| { rm -f "$2.tmp"; die "$1 ist kein öffentlicher Schlüssel (PEM, -----BEGIN PUBLIC KEY-----)."; }
	mv -f "$2.tmp" "$2"
}
fingerprint() { openssl pkey -pubin -in "$1" -outform DER | openssl dgst -sha256 | sed 's/.*= //'; }
take_key "$PUBLIC_KEY_FILE" "$OUT/public_key.pem"
take_key "$LAUNCHER_KEY_FILE" "$OUT/launcher_public_key.pem"
[ "$(fingerprint "$OUT/public_key.pem")" != "$(fingerprint "$OUT/launcher_public_key.pem")" ] \
	|| die "Spiel und Launcher brauchen verschiedene Schlüssel (--public-key und --launcher-key sind gleich)."

echo "==> Baue Launcher $(helper get-setting project.godot application config/version)"
echo "  Fingerabdruck Spiel-Schlüssel:    $(fingerprint "$OUT/public_key.pem")"
echo "  Fingerabdruck Launcher-Schlüssel: $(fingerprint "$OUT/launcher_public_key.pem")"
rm -rf "${OUT:?}/src" "${OUT:?}/linux" "${OUT:?}/windows"
rm -f "${OUT:?}/MongoPartyLauncher-Linux.zip" "${OUT:?}/MongoPartyLauncher-Windows.zip"
mkdir -p "$SRC"
# Bau-Kopie: Nur dort werden die Schlüssel eingetragen, project.godot im Repo bleibt leer.
tar --exclude=./.godot --exclude=./build --exclude=./.git -cf - . | tar -xf - -C "$SRC"
helper set-setting-file "$SRC/project.godot" mongo_party update/public_key "$OUT/public_key.pem"
helper set-setting-file "$SRC/project.godot" mongo_party update/launcher_public_key "$OUT/launcher_public_key.pem"

"$GODOT" --headless --path "$SRC" --import >"$OUT/import.log" 2>&1 || true
export_preset() {
	mkdir -p "$(dirname "$2")"
	if ! "$GODOT" --headless --path "$SRC" --export-release "$1" "$2" >"$OUT/export.log" 2>&1 || [ ! -s "$2" ]; then
		tail -n 30 "$OUT/export.log" >&2
		die "Export \"$1\" fehlgeschlagen (Log: $OUT/export.log). Sind die Export-Vorlagen für $GODOT_VERSION_NEEDED installiert?"
	fi
	echo "  $1 -> ${2#"$ROOT"/}"
}
export_preset Linux "$OUT/linux/MongoPartyLauncher.x86_64"
export_preset Windows "$OUT/windows/MongoPartyLauncher.exe"
helper zip "$OUT/MongoPartyLauncher-Linux.zip" "$OUT/linux/MongoPartyLauncher.x86_64"
helper zip "$OUT/MongoPartyLauncher-Windows.zip" --prefix MongoPartyLauncher \
	"$OUT/windows/MongoPartyLauncher.exe" "$OUT/windows/MongoPartyLauncher.pck"
echo "==> Fertig: build/MongoPartyLauncher-Linux.zip, build/MongoPartyLauncher-Windows.zip"
