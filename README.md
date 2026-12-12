# Mongo Party Launcher

Launcher für das Partyspiel **Mongo Party** (Linux und Windows). Er holt das Spiel aus den
GitHub-Releases von [devjosh8/mongo-party](https://github.com/devjosh8/mongo-party), hält es
aktuell und startet es.

## Download

**[Neueste Version auf der Releases-Seite](https://github.com/devjosh8/mongo-party-launcher/releases/latest)**
(direkt: [Windows](https://github.com/devjosh8/mongo-party-launcher/releases/download/latest/MongoPartyLauncher-Windows.zip),
[Linux](https://github.com/devjosh8/mongo-party-launcher/releases/download/latest/MongoPartyLauncher-Linux.zip)).
Zip entpacken und starten. In den Release-Notizen stehen die Fingerabdrücke der beiden
eingebauten Prüfschlüssel (Spiel und Launcher).

## Was er tut

1. Er sieht zuerst nach einem neueren **Launcher**. Gibt es einen, lädt und prüft er ihn wie das
   Spiel (Schritte 2 und 3), ersetzt sich selbst und startet neu. Klappt das nicht, sagt er
   kurz warum und macht mit dem Spiel weiter.
2. Er lädt `manifest.json` aus dem neuesten Release des Spiels und prüft die **Signatur** mit
   dem eingebauten öffentlichen Schlüssel.
3. Gibt es eine neuere Version, lädt er das Paket für Windows oder Linux aus demselben Release,
   prüft Größe und **SHA-256**, entpackt es und schaltet erst danach um. Die vorherige Version
   bleibt als Rückfall liegen.
4. „Spielen“ startet das Spiel. Die Adresse des Spielservers trägst du dort im Hauptmenü ein.
5. Fehlen im System Zertifikate für die sichere Verbindung zu GitHub, nimmt er sein eigenes
   Zertifikatspaket.
6. Ohne Internet oder bei Fehlern lässt sich die installierte Version trotzdem starten.

Ablage im Benutzerordner: Linux `~/.local/share/MongoPartyLauncher/`, Windows
`%APPDATA%\MongoPartyLauncher\` (`launcher.cfg`, `versions/`, `downloads/`,
`launcher_start`, `launcher_versuch`).

Braucht ein Spiel-Release einen neueren Launcher, steht im Manifest `min_launcher_version`.
Normalerweise hat sich der Launcher dann schon selbst aktualisiert. Ging das nicht, zeigt er
„Dein Launcher ist zu alt“ und einen Knopf zur Releases-Seite.

### Selbst-Update

Vor dem Tausch macht der neue Launcher einen Probelauf (`--selbsttest=VERSION`). Dann wird der
alte als `MongoPartyLauncher.alt.exe` (Linux `.alt.x86_64`) gesichert, der neue an seine Stelle
gesetzt und gestartet. Meldet der sich nicht, kommt der alte zurück. Die Sicherung verschwindet
beim nächsten Aufräumen. Fehlt nach einem Absturz mitten im Tausch die eigentliche Startdatei
(nur Windows), die Sicherung starten: Sie stellt sie wieder her. Ein Paket, das nicht lief,
wird nicht von allein noch einmal versucht, nur über „Erneut prüfen“.

Launcher bis 1.2.0 können das noch nicht und müssen einmal von Hand ersetzt werden.

Sicherheit und Restrisiken: [SECURITY.md](SECURITY.md).

## Spiel-Release: Dateien und Manifest

Bei jedem Push auf `main` legt das Spiel-Repo (`tools/release.sh` im GitHub-Workflow) ein
Release mit dem Tag `v<version>` an, mit drei Dateien:

| Datei | Inhalt |
|---|---|
| `manifest.json` | signiertes Manifest (Inhalt und Unterschrift in einer Datei) |
| `MongoParty-<version>-linux.zip` | Spiel für Linux |
| `MongoParty-<version>-windows.zip` | Spiel für Windows |

`manifest.json` ist ein Umschlag:

```json
{ "format": 2, "data": "<Manifest als JSON-Text>", "signature": "<Base64>" }
```

`signature` = RSA-Signatur (PKCS#1 v1.5, SHA-256) über genau die Bytes von `data` (reines ASCII).
`data` enthält:

| Feld | Bedeutung |
|---|---|
| `format` | `2` (`MANIFEST_FORMAT` in `updater.gd`); größer = neuerer Launcher nötig |
| `game` | `"mongo-party"` |
| `version` | Spielversion `Zahl.Zahl.Zahl`; das Tag muss `v<version>` heißen |
| `released` | Zeitpunkt (UTC, ISO 8601) |
| `notes` | Änderungsnotizen (werden angezeigt) |
| `min_launcher_version` | ältester Launcher, der dieses Release installieren darf |
| `game_port` | UDP-Port des Spielservers (optional, der Launcher nutzt ihn nicht) |
| `platforms` | `linux` und `windows`, je `file` (Dateiname im Release), `size` (Bytes), `sha256` (hex), `executable` (Startdatei im Zip) |

Das **Launcher-Release** `latest` enthält ebenso ein `manifest.json` (`tools/sign_launcher.sh`),
gleicher Umschlag, aber mit einem **eigenen Schlüssel** (siehe „Bauen“). Unterschiede: `game` ist `"mongo-party-launcher"`,
`platforms.windows` hat zusätzlich `folder` (Ordner im Zip), `notes`, `min_launcher_version` und
`game_port` fehlen.

Neue optionale Felder sind jederzeit möglich. Wer ein Feld ändert oder entfernt, erhöht
`format` **und** bringt vorher einen neuen Launcher heraus.

## Bauen

Veröffentlicht wird automatisch: `.github/workflows/release.yml` baut bei jedem Push auf `main`
(oder von Hand über „Run workflow“) mit Godot 4.7.2 und hängt beide Zips an das Release
**`latest`**. Verteilte Launcher aktualisieren sich darauf, sobald die Version in `project.godot`
höher ist.

Es gibt **zwei Schlüsselpaare**: eins für Spiel-Releases (privat nur im Spiel-Repo und bei Josh)
und eins für Launcher-Releases (privat nur im Launcher-Repo und bei Josh). Wer das Launcher-Repo
betreut, kommt so nie an den Schlüssel des Spiels. Der Launcher prüft jedes Update nur mit dem
passenden öffentlichen Schlüssel; Bauen und Signieren brechen ab, wenn beide gleich sind oder
vertauscht werden.

Einmalig nötig (Settings → Secrets and variables → Actions → Variables), ohne sie bricht der
Workflow ab:

| Variable | Inhalt |
|---|---|
| `LAUNCHER_PUBLIC_KEY` | **öffentlicher** Schlüssel der Spiel-Releases; Josh gibt ihn im Spiel-Repo mit `tools/release.sh --public-key` aus |
| `LAUNCHER_SELF_PUBLIC_KEY` | **öffentlicher** Schlüssel der Launcher-Releases |

Ebenfalls einmalig: Secret `LAUNCHER_RELEASE_KEY` im Environment `release` (Settings →
Environments, nur Branch `main` erlauben) mit dem **privaten** Launcher-Schlüssel. Damit signiert
der Workflow `manifest.json`. Fehlt das Secret, erscheint das Release ohne Manifest (Warnung im
Workflow) und kein Launcher aktualisiert sich. Passt es nicht zu `LAUNCHER_SELF_PUBLIC_KEY` oder
ist es der Schlüssel des Spiels, bricht der Workflow vor dem Hochladen ab. Der private Schlüssel
des Spiels gehört nicht hierher, auch nicht als Secret.

Launcher-Schlüssel erzeugen (einmal, danach sicher aufbewahren wie den des Spiels):

```bash
mkdir -p ~/.config/mongo-party && (umask 077; openssl genpkey -algorithm RSA \
  -pkeyopt rsa_keygen_bits:4096 -out ~/.config/mongo-party/launcher_key.pem)
openssl pkey -in ~/.config/mongo-party/launcher_key.pem -pubout   # -> LAUNCHER_SELF_PUBLIC_KEY
```

Lokal (Godot 4.7.2 mit Export-Vorlagen, `python3`, `openssl`):

```bash
tools/build_launcher.sh --public-key public_key.pem --launcher-key launcher_public_key.pem
LAUNCHER_KEY=~/.config/mongo-party/launcher_key.pem tools/sign_launcher.sh   # nur für ein Selbst-Update
```

Nach einer Änderung die Version in `project.godot` (`application/config/version`) erhöhen.

## Testen

```bash
GODOT=/pfad/zu/godot tests/run_tests.py
```

Baut den Launcher und prüft ihn gegen ein nachgestelltes GitHub (`tests/fake_github.py`: HTTPS
mit Wegwerf-Zertifikat, Weiterleitungen wie beim echten GitHub). Am Ende ersetzt sich ein echter
Launcher durch eine neuere Version (`tests/selbst_update.py`), auch mit Abbruch bei jedem Schritt.
`.github/workflows/test.yml` macht das bei jedem Pull Request unter Linux und Windows. Schalter des Launchers:
`--auto-update` (ohne Fenster prüfen und installieren, Exit-Code 0/1).

## Aufbau

| Datei | Inhalt |
|---|---|
| `updater.gd` | Logik: Manifest laden und prüfen, Download, Entpacken, Umschalten, Start |
| `self_updater.gd` | Selbst-Update des Launchers (baut auf `updater.gd` auf) |
| `launcher.gd` | Oberfläche (aus Code gebaut) |
| `tools/` | Bauen (`build_launcher.sh`, `launcher_helper.py`), Launcher-Manifest signieren (`sign_launcher.sh`), Icon der Windows-Exe prüfen (`icon_pruefen.py`) |
| `icon.svg`, `icon.ico` | Icon, dieselben Dateien wie im Spiel-Repo (dort bauen und hierher kopieren) |
| `tests/` | Prüfungen |
| `assets/` | Schrift Luckiest Guy (Apache-2.0), Hintergrundbild, Zertifikatspaket |

### Zertifikate

`assets/ca-bundle.crt` sind die Wurzelzertifikate von Mozilla, unverändert aus
[bagder/ca-bundle](https://github.com/bagder/ca-bundle/tree/d6e39fface9f90823ad6e0f236c6684280cc42b9)
(Commit `d6e39ff`, Stand 9.12.2026, dieselbe Quelle wie bei Godot). Godot hat zwar selbst so ein
Paket, nimmt es aber nur, wenn das System gar keine Zertifikate hat, und gibt es Skripten nicht
heraus. Erneuern: Datei ersetzen und hier Commit und Stand nachtragen.

## Lizenz

[MIT](LICENSE), Copyright Josh (devjosh8) und Niklas Mennigen. Die Schrift Luckiest Guy steht
unter Apache-2.0 (`assets/LuckiestGuy-LICENSE.txt`), das Zertifikatspaket `assets/ca-bundle.crt`
unter [MPL 2.0](https://mozilla.org/MPL/2.0/).
