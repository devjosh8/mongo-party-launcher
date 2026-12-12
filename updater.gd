extends Node
## Update-Logik des Launchers: signiertes Manifest aus dem neuesten GitHub-Release des
## Spiels laden und prüfen, Paket herunterladen, SHA-256 prüfen, entpacken, umschalten,
## aufräumen und das Spiel starten. Denselben Weg nutzt self_updater.gd für den Launcher.
## Keine Oberfläche: launcher.gd zeigt nur an, was hier passiert.
##
## Ablage im Benutzerdatenordner (Linux ~/.local/share/MongoPartyLauncher,
## Windows %APPDATA%\MongoPartyLauncher):
##   launcher.cfg            installierte und vorherige Version, Startdatei
##   versions/<version>/     entpacktes Spiel
##   downloads/              halb fertige Downloads (werden aufgeräumt)

signal status_changed(text: String)
signal progress_changed(done: int, total: int)

## GitHub-Repo (OWNER/NAME), aus dessen Releases das Spiel kommt. Fest eingebaut.
const GAME_REPO := "devjosh8/mongo-party"
## GitHub-Repo, aus dessen Release "latest" der Launcher sich selbst aktualisiert.
const LAUNCHER_REPO := "devjosh8/mongo-party-launcher"
## Seite mit dem neuesten Launcher, falls das Selbst-Update nicht klappt.
const LAUNCHER_PAGE := "https://github.com/" + LAUNCHER_REPO + "/releases/latest"

const MANIFEST_FORMAT := 2
const MANIFEST_FILE := "manifest.json"
const STATE_PATH := "user://launcher.cfg"
const VERSIONS_DIR := "user://versions"
const DOWNLOADS_DIR := "user://downloads"
const MANIFEST_TIMEOUT_SEC := 15.0
## Mehr braucht ein Manifest nie; schützt vor endlosen Antworten.
const MANIFEST_MAX_BYTES := 256 * 1024
const PACKAGE_MAX_BYTES := 1024 * 1024 * 1024
## GitHub leitet Downloads auf seine Ablage um (normal: 1 bis 2 Sprünge).
const MAX_REDIRECTS := 5
## Mozillas Zertifikate, falls im System welche fehlen (Herkunft: README.md, „Zertifikate“).
const CA_BUNDLE := "res://assets/ca-bundle.crt"
## Außerhalb dieser Jahre geht die Uhr des Rechners sicher falsch.
const CLOCK_YEARS := [2026, 2040]

## Was dieser Updater lädt (self_updater.gd trägt hier den Launcher ein).
var repo := GAME_REPO
var manifest_game := "mongo-party"
## Projekteinstellung mit dem Prüfschlüssel: Spiel und Launcher haben verschiedene.
var key_setting := "mongo_party/update/public_key"
var product := "Spiel"

## Ergebnis von check(): Manifest-Inhalt (Dictionary) oder leer.
var manifest: Dictionary = {}
## Letzte Fehlermeldung (Deutsch, für Spieler verständlich).
var last_error := ""
## Letztes check() kam gar nicht bis zum Manifest (offline, 404, Störung).
var unreachable := false
## Letztes check() fand ein Manifest, das einen neueren Launcher braucht.
var manifest_too_new := false

## Zuletzt half das Zertifikatspaket: gleich damit anfangen (gilt auch für self_updater.gd).
static var _bundle_helped := false

var _http: HTTPRequest
var _cancelled := false


func _ready() -> void:
	_http = HTTPRequest.new()
	_http.use_threads = true
	_http.download_chunk_size = 256 * 1024
	# Weiterleitungen verfolgt _fetch() selbst, um jedes Ziel zu prüfen.
	_http.max_redirects = 0
	_http.accept_gzip = false
	add_child(_http)


func _process(_delta: float) -> void:
	if _http.get_http_client_status() == HTTPClient.STATUS_BODY:
		progress_changed.emit(_http.get_downloaded_bytes(), _http.get_body_size())


# --- Einstellungen -------------------------------------------------------------

static func launcher_version() -> String:
	return str(ProjectSettings.get_setting("application/config/version", "0.0.0"))


# --- Adressen bei GitHub -------------------------------------------------------

func manifest_url() -> String:
	return "https://github.com/%s/releases/latest/download/%s" % [repo, MANIFEST_FILE]


## Paket aus dem Release der signierten Version. Das Manifest nennt nur den Dateinamen.
func package_url(version: String, file: String) -> String:
	return "https://github.com/%s/releases/download/v%s/%s" % [repo, version, file]


## Erlaubt sind nur https-Adressen der Releases von from_repo und GitHubs eigene
## Ablage (*.githubusercontent.com), auf die GitHub Downloads umleitet.
static func is_allowed_url(url: String, from_repo := GAME_REPO) -> bool:
	var parts := url.split("?", true, 1)
	if ".." in parts[0]:
		return false
	var escaped := from_repo.replace(".", "\\.")
	var release := RegEx.create_from_string(
			"(?i)^https://github\\.com/%s/releases/(latest/download|download/[A-Za-z0-9._-]+)/[A-Za-z0-9._-]+$" % escaped)
	var storage := RegEx.create_from_string(
			"^https://[a-z0-9-]+\\.githubusercontent\\.com/[A-Za-z0-9._~%/-]+$")
	return release.search(parts[0]) != null or storage.search(parts[0]) != null


## Öffentlicher Schlüssel (PEM) für das, was dieser Updater lädt, beim Bauen eingetragen
## (tools/build_launcher.sh).
func public_key_pem() -> String:
	return str(ProjectSettings.get_setting(key_setting, ""))


static func platform_key() -> String:
	match OS.get_name():
		"Linux", "FreeBSD":
			return "linux"
		"Windows":
			return "windows"
	return ""


# --- Installierter Zustand -----------------------------------------------------

func installed_version() -> String:
	var version: String = _load_state().get_value("install", "current", "")
	if version.is_empty() or not FileAccess.file_exists(_executable_of(version)):
		return ""
	return version


func previous_version() -> String:
	var version: String = _load_state().get_value("install", "previous", "")
	if version.is_empty() or not FileAccess.file_exists(_executable_of(version)):
		return ""
	return version


func _executable_of(version: String) -> String:
	var exe: String = _load_state().get_value("executables", version, "")
	if exe.is_empty():
		return ""
	return VERSIONS_DIR.path_join(version).path_join(exe)


func _load_state() -> ConfigFile:
	var cfg := ConfigFile.new()
	cfg.load(STATE_PATH)
	return cfg


# --- Laden von GitHub ----------------------------------------------------------

## Lädt url und folgt dabei Weiterleitungen, aber nur zu erlaubten Adressen.
## file leer = Antwort im Speicher ("body"). Ergebnis: error (leer = gut), code
## (letzter HTTP-Status), redirects (Zahl der Sprünge), body.
## Scheitert die sichere Verbindung, folgt je Anfrage genau ein zweiter Versuch mit CA_BUNDLE
## statt der Zertifikate des Systems (oder umgekehrt): Windows lädt manche Wurzelzertifikate
## erst bei Bedarf nach, Godot sieht sie dann nicht. Geprüft wird das Zertifikat immer.
func _fetch(url: String, file: String, max_bytes: int, timeout: float) -> Dictionary:
	var answer := {"error": "", "code": 0, "redirects": 0, "body": PackedByteArray()}
	_http.download_file = file
	_http.body_size_limit = max_bytes
	_http.timeout = timeout
	var bundle := _bundle_helped
	var retried := false
	while true:
		if not is_allowed_url(url, repo):
			push_warning("Adresse nicht erlaubt: " + url.get_slice("?", 0))
			answer["error"] = "GitHub hat auf eine unerwartete Adresse verwiesen. Aus Sicherheitsgründen wurde nichts geladen."
			break
		_http.set_tls_options(TLSOptions.client(load(CA_BUNDLE) as X509Certificate if bundle else null))
		var err := _http.request(url)
		if err != OK:
			answer["error"] = "GitHub ist nicht erreichbar (%s)." % error_string(err)
			break
		var result: Array = await _http.request_completed
		if _cancelled:
			answer["error"] = "Download abgebrochen."
			break
		if result[0] == HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR and not retried:
			retried = true
			bundle = not bundle
			continue
		if result[1] > 0:
			_bundle_helped = bundle
			retried = false
		answer["code"] = result[1]
		if result[1] in [301, 302, 303, 307, 308]:
			answer["redirects"] += 1
			if answer["redirects"] > MAX_REDIRECTS:
				answer["error"] = "GitHub leitet zu oft weiter. Versuche es später noch einmal."
				break
			url = _header(result[2], "location")
			continue
		answer["error"] = _describe_http_result(result[0], result[1])
		answer["body"] = result[3]
		break
	_http.download_file = ""
	return answer


static func _header(headers: PackedStringArray, key: String) -> String:
	for line in headers:
		if line.get_slice(":", 0).strip_edges().to_lower() == key:
			return line.substr(line.find(":") + 1).strip_edges()
	return ""


# --- Manifest ------------------------------------------------------------------

## Lädt und prüft das Manifest des neuesten Releases. true = manifest ist gültig.
func check() -> bool:
	manifest = {}
	last_error = ""
	unreachable = false
	manifest_too_new = false
	_cancelled = false
	if platform_key().is_empty():
		return _fail("Dieses Betriebssystem (%s) wird nicht unterstützt." % OS.get_name())
	status_changed.emit("Suche nach Updates ...")
	var answer: Dictionary = await _fetch(manifest_url(), "", MANIFEST_MAX_BYTES, MANIFEST_TIMEOUT_SEC)
	unreachable = answer["code"] == 404 or not answer["error"].is_empty()
	if answer["code"] == 404:
		return _fail(_missing_manifest_text(answer["redirects"]))
	if not answer["error"].is_empty():
		return _fail(answer["error"])
	var body: PackedByteArray = answer["body"]
	return _parse_signed_manifest(body.get_string_from_utf8())


func _missing_manifest_text(redirects: int) -> String:
	# Ohne Release antwortet GitHub sofort mit 404, sonst erst nach der Weiterleitung.
	return "Es gibt noch kein veröffentlichtes Spiel." if redirects == 0 \
			else "Das neueste Spiel-Release ist unvollständig (%s fehlt)." % MANIFEST_FILE


## Die Datei manifest.json ist ein Umschlag: {"format", "data", "signature"}.
## "data" ist das eigentliche Manifest als JSON-Text, "signature" die Base64-Signatur
## (RSA, SHA-256) genau dieser Bytes, erstellt mit dem privaten Signierschlüssel von
## tools/release.sh im Spiel-Repo (Launcher: tools/sign_launcher.sh, eigener Schlüssel). Format: README.md, Abschnitt „Manifest-Format“.
func _parse_signed_manifest(text: String) -> bool:
	var envelope: Variant = JSON.parse_string(text)
	if not envelope is Dictionary or not envelope.has("data") or not envelope.has("signature"):
		return _fail("Die Update-Informationen sind beschädigt.")
	var data := str(envelope["data"])
	var pem := public_key_pem()
	if pem.strip_edges().is_empty():
		return _fail("In diesem Launcher ist kein Schlüssel zum Prüfen der Updates eingetragen.")
	var key := CryptoKey.new()
	if key.load_from_string(pem, true) != OK:
		return _fail("Der eingebaute Prüfschlüssel des Launchers ist ungültig.")
	var signature := Marshalls.base64_to_raw(str(envelope["signature"]))
	if signature.is_empty() or not Crypto.new().verify(
			HashingContext.HASH_SHA256, data.sha256_buffer(), signature, key):
		return _fail("Die Update-Informationen sind nicht korrekt signiert. Das Update wird aus Sicherheitsgründen nicht installiert.")
	var parsed: Variant = JSON.parse_string(data)
	if not parsed is Dictionary:
		return _fail("Die Update-Informationen sind beschädigt.")
	var m: Dictionary = parsed
	if str(m.get("game", "")) != manifest_game or int(m.get("format", 0)) < MANIFEST_FORMAT:
		return _fail("Die Update-Informationen passen nicht zu diesem Launcher.")
	if int(m.get("format", 0)) > MANIFEST_FORMAT:
		manifest_too_new = true
		return _fail("Die Update-Informationen sind zu neu für diesen Launcher. Bitte lade den neuen Launcher herunter.")
	var platforms: Variant = m.get("platforms")
	var entry: Variant = platforms.get(platform_key()) if platforms is Dictionary else null
	if not is_valid_version(str(m.get("version", ""))) or not entry is Dictionary:
		return _fail("Im neuesten Release gibt es keine %sversion für %s." % [product, OS.get_name()])
	var size := int(entry.get("size", 0))
	if not _is_release_file_name(str(entry.get("file", ""))):
		return _fail("Das Paket liegt laut Update-Informationen außerhalb des Releases. Es wird aus Sicherheitsgründen nicht geladen.")
	if str(entry.get("sha256", "")).length() != 64 or size < 1 or size > PACKAGE_MAX_BYTES \
			or not _is_plain_file_name(str(entry.get("executable", ""))):
		return _fail("Die Update-Informationen sind beschädigt.")
	manifest = m
	return true


func latest_version() -> String:
	return str(manifest.get("version", ""))


func release_notes() -> String:
	return str(manifest.get("notes", ""))


## Leer = dieser Launcher ist neu genug, sonst die verlangte Mindestversion.
func required_launcher_version() -> String:
	var needed := str(manifest.get("min_launcher_version", ""))
	if is_valid_version(needed) and compare_versions(launcher_version(), needed) < 0:
		return needed
	return ""


func update_available() -> bool:
	if manifest.is_empty():
		return false
	var installed := installed_version()
	return installed.is_empty() or compare_versions(latest_version(), installed) > 0


# --- Installation --------------------------------------------------------------

## Lädt die Version aus dem Manifest herunter und installiert sie. true = erfolgreich.
func install() -> bool:
	last_error = ""
	_cancelled = false
	if manifest.is_empty():
		return _fail("Keine Update-Informationen geladen.")
	if not required_launcher_version().is_empty():
		return _fail("Für dieses Update brauchst du einen neueren Launcher (mindestens %s)." % required_launcher_version())
	var version := latest_version()
	var exe := str(manifest["platforms"][platform_key()]["executable"])
	var archive: String = await _download_package()
	if archive.is_empty():
		return false
	DirAccess.make_dir_recursive_absolute(VERSIONS_DIR)
	var ok: bool = await _extract(archive, VERSIONS_DIR.path_join(version), exe)
	DirAccess.remove_absolute(archive)
	if not ok:
		return false

	# Erst jetzt umschalten: Die bisherige Version wird zur "vorherigen".
	var state := _load_state()
	var current: String = state.get_value("install", "current", "")
	if current != version and not current.is_empty():
		state.set_value("install", "previous", current)
	state.set_value("install", "current", version)
	state.set_value("executables", version, exe)
	state.save(STATE_PATH)
	_cleanup()
	status_changed.emit("Version %s ist installiert." % version)
	return true


## Lädt das Paket aus dem Manifest und prüft Größe und SHA-256. Rückgabe: Pfad oder leer.
func _download_package() -> String:
	var version := latest_version()
	var entry: Dictionary = manifest["platforms"][platform_key()]
	var expected_sha := str(entry["sha256"]).to_lower()
	var expected_size := int(entry["size"])
	var file := str(entry["file"])
	DirAccess.make_dir_recursive_absolute(DOWNLOADS_DIR)
	var archive := DOWNLOADS_DIR.path_join("%s-%s-%s.zip" % [manifest_game, version, platform_key()])
	DirAccess.remove_absolute(archive)

	status_changed.emit("Lade %s %s herunter ..." % ["Version" if repo == GAME_REPO else product, version])
	# Nie mehr annehmen, als das signierte Manifest ankündigt (Platte volllaufen lassen).
	var answer: Dictionary = await _fetch(package_url(version, file), archive, expected_size, 0.0)
	if not answer["error"].is_empty():
		DirAccess.remove_absolute(archive)
		if answer["code"] == 404:
			answer["error"] = "Das neueste %s-Release ist unvollständig (%s fehlt)." % [product, file]
		_fail(answer["error"])
		return ""

	status_changed.emit("Prüfe Download ...")
	await get_tree().process_frame
	var size := FileAccess.open(archive, FileAccess.READ).get_length() if FileAccess.file_exists(archive) else -1
	var actual_sha := FileAccess.get_sha256(archive).to_lower()
	if size != expected_size or actual_sha != expected_sha:
		DirAccess.remove_absolute(archive)
		push_warning("SHA-256 falsch: erwartet %s, bekommen %s (Größe %d/%d)" % [expected_sha, actual_sha, size, expected_size])
		_fail("Der Download ist beschädigt (Prüfsumme stimmt nicht) und wurde verworfen. Bitte versuche es noch einmal.")
		return ""
	status_changed.emit("Entpacke Version %s ..." % version)
	return archive


func cancel() -> void:
	_cancelled = true
	_http.cancel_request()
	_http.request_completed.emit(HTTPRequest.RESULT_CANT_CONNECT, 0, PackedStringArray(), PackedByteArray())


## Entpackt archive nach target; exe ist die Startdatei darin.
func _extract(archive: String, target: String, exe: String) -> bool:
	var zip := ZIPReader.new()
	if zip.open(archive) != OK:
		return _fail("Das heruntergeladene Paket lässt sich nicht öffnen.")
	var temp := target + ".tmp"
	_remove_tree(temp)
	DirAccess.make_dir_recursive_absolute(temp)
	var files := zip.get_files()
	var index := 0
	for name: String in files:
		index += 1
		progress_changed.emit(index, files.size())
		if not _is_safe_zip_path(name):
			zip.close()
			_remove_tree(temp)
			return _fail("Das Paket enthält einen ungültigen Dateipfad und wurde verworfen.")
		if name.ends_with("/"):
			DirAccess.make_dir_recursive_absolute(temp.path_join(name))
			continue
		var out_path := temp.path_join(name)
		DirAccess.make_dir_recursive_absolute(out_path.get_base_dir())
		var file := FileAccess.open(out_path, FileAccess.WRITE)
		if file == null:
			zip.close()
			_remove_tree(temp)
			return _fail("Konnte nicht entpacken (%s). Ist die Festplatte voll?" % error_string(FileAccess.get_open_error()))
		file.store_buffer(zip.read_file(name))
		file.close()
		await get_tree().process_frame
	zip.close()
	var exe_path := temp.path_join(exe)
	if not FileAccess.file_exists(exe_path):
		_remove_tree(temp)
		return _fail("Im Paket fehlt die Datei %s." % exe)
	_make_executable(exe_path)
	_remove_tree(target)
	if DirAccess.rename_absolute(temp, target) != OK:
		_remove_tree(temp)
		return _fail("Die neue Version konnte nicht eingerichtet werden.")
	return true


static func _make_executable(path: String) -> void:
	if OS.get_name() != "Windows":
		FileAccess.set_unix_permissions(path,
				FileAccess.UNIX_READ_OWNER | FileAccess.UNIX_WRITE_OWNER | FileAccess.UNIX_EXECUTE_OWNER
				| FileAccess.UNIX_READ_GROUP | FileAccess.UNIX_EXECUTE_GROUP
				| FileAccess.UNIX_READ_OTHER | FileAccess.UNIX_EXECUTE_OTHER)


static func _is_safe_zip_path(name: String) -> bool:
	if name.is_empty() or name.begins_with("/") or name.begins_with("\\") or ":" in name:
		return false
	for part in name.replace("\\", "/").split("/"):
		if part == "..":
			return false
	return true


## Löscht alles außer der aktuellen und der vorherigen Version.
func _cleanup() -> void:
	var keep := [installed_version(), previous_version()]
	var dir := DirAccess.open(VERSIONS_DIR)
	if dir != null:
		for name in dir.get_directories():
			if not name in keep:
				_remove_tree(VERSIONS_DIR.path_join(name))
	_remove_tree(DOWNLOADS_DIR)
	var state := _load_state()
	if state.has_section("executables"):
		for version: String in state.get_section_keys("executables"):
			if not version in keep:
				state.erase_section_key("executables", version)
		state.save(STATE_PATH)


static func _remove_tree(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	for name in dir.get_files():
		DirAccess.remove_absolute(path.path_join(name))
	for name in dir.get_directories():
		_remove_tree(path.path_join(name))
	DirAccess.remove_absolute(path)


# --- Spiel starten -------------------------------------------------------------

## Startet die installierte Version (bei Problemen die vorherige). Rückgabe: Prozess-ID oder -1.
func launch() -> int:
	for version in [installed_version(), previous_version()]:
		if version.is_empty():
			continue
		var exe := ProjectSettings.globalize_path(_executable_of(version))
		var pid := OS.create_process(exe, PackedStringArray())
		if pid > 0:
			return pid
		push_warning("Start fehlgeschlagen: " + exe)
	last_error = "Das Spiel konnte nicht gestartet werden. Lass den Launcher die Version neu herunterladen."
	return -1


# --- Hilfsfunktionen -----------------------------------------------------------

## Nur ein schlichter Dateiname ohne Ordner (Startdatei aus dem Manifest).
static func _is_plain_file_name(name: String) -> bool:
	return not name.is_empty() and name.is_valid_filename() and not name.begins_with(".") \
			and not name.contains("/") and not name.contains("\\")


## Paketname im Release: nur Buchstaben, Ziffern, Punkt, Strich, Unterstrich.
static func _is_release_file_name(name: String) -> bool:
	return RegEx.create_from_string("^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$").search(name) != null and not ".." in name


## Versionen der Form 1.2.3.
static func is_valid_version(version: String) -> bool:
	return RegEx.create_from_string("^[0-9]{1,6}\\.[0-9]{1,6}\\.[0-9]{1,6}$").search(version) != null


## -1, wenn a < b; 0 bei Gleichheit; 1, wenn a > b.
static func compare_versions(a: String, b: String) -> int:
	var pa := a.split(".")
	var pb := b.split(".")
	for i in maxi(pa.size(), pb.size()):
		var x := int(pa[i]) if i < pa.size() else 0
		var y := int(pb[i]) if i < pb.size() else 0
		if x != y:
			return -1 if x < y else 1
	return 0


func _describe_http_result(result: int, code: int) -> String:
	if code == 403 or code == 429:
		return "GitHub nimmt gerade keine weiteren Anfragen an. Versuche es in ein paar Minuten noch einmal."
	if code >= 500:
		return "GitHub hat gerade eine Störung (HTTP %d). Versuche es später noch einmal." % code
	match result:
		HTTPRequest.RESULT_SUCCESS:
			if code == 200:
				return ""
			return "GitHub meldet einen Fehler (HTTP %d)." % code
		HTTPRequest.RESULT_CANT_RESOLVE, HTTPRequest.RESULT_CANT_CONNECT, HTTPRequest.RESULT_CONNECTION_ERROR:
			return "Keine Verbindung zu GitHub. Bist du online?"
		HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR:
			return _tls_help(int(Time.get_unix_time_from_system()))
		HTTPRequest.RESULT_TIMEOUT:
			return "GitHub antwortet nicht (Zeitüberschreitung)."
		HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED:
			return "Es kamen mehr Daten als angekündigt. Der Download wurde aus Sicherheitsgründen verworfen."
		HTTPRequest.RESULT_DOWNLOAD_FILE_CANT_OPEN, HTTPRequest.RESULT_DOWNLOAD_FILE_WRITE_ERROR:
			return "Die Datei konnte nicht gespeichert werden. Ist die Festplatte voll?"
	return "Fehler beim Laden von GitHub (Code %d)." % result


## Hilfe, wenn auch das Zertifikatspaket nichts nützt. now = Uhr des Rechners (Unix-Zeit, UTC).
static func _tls_help(now: int) -> String:
	var date := Time.get_datetime_dict_from_unix_time(now)
	if date["year"] < CLOCK_YEARS[0] or date["year"] > CLOCK_YEARS[1]:
		return "Keine sichere Verbindung zu GitHub: Die Uhr deines Rechners geht falsch (%02d.%02d.%d). Stelle Datum und Uhrzeit richtig und drücke „Erneut prüfen“." \
				% [date["day"], date["month"], date["year"]]
	return "Keine sichere Verbindung zu GitHub. Prüfe bitte: Stimmen Datum und Uhrzeit? Blockiert ein Virenscanner oder eine Firewall den Launcher? Sind alle %s installiert? Drücke danach „Erneut prüfen“." \
			% ("Windows-Updates" if OS.get_name() == "Windows" else "Systemupdates")


func _fail(message: String) -> bool:
	last_error = message
	push_warning(message)
	return false
