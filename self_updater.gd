extends "res://updater.gd"
## Selbst-Update des Launchers: gleicher Weg wie beim Spiel (updater.gd), aber aus dem Release
## "latest" des Launcher-Repos. Statt einen Ordner umzuschalten, tauscht es die Dateien des
## laufenden Launchers aus und startet ihn neu.
##
## Im Ordner des Launchers liegen dabei kurzzeitig:
##   .launcher-update/             Sperre gegen einen zweiten Launcher, darin die neuen Dateien
##   MongoPartyLauncher.alt.exe    Sicherung (dazu .alt.pck), startbar; stellt das Original
##                                 wieder her, falls der Tausch mittendrin abbrach
## Im Benutzerordner:
##   launcher_start                Version des zuletzt gestarteten Launchers
##   launcher_versuch              SHA-256 des zuletzt ausprobierten Pakets (gegen Schleifen)

const START_FILE := "user://launcher_start"
const ATTEMPT_FILE := "user://launcher_versuch"
const BACKUP := ".alt"
## So lange darf der neue Launcher für Probelauf und Start höchstens brauchen.
const START_TIMEOUT_SEC := 60.0
## Wer die Sperre hält, erneuert sie laufend. Eine ältere stammt von einem Absturz.
const LOCK_STALE_SEC := 60

## Prozess-ID des neuen Launchers nach einem geglückten install().
var new_pid := -1

## Gleich am Anfang merken: Unter Linux zeigt der Pfad nach dem Tausch auf die gelöschte Datei.
var _exe := OS.get_executable_path()
var _work_dir := _exe.get_base_dir().path_join(".launcher-update")
var _has_lock := false
var _next_beat := 0


func _init() -> void:
	repo = LAUNCHER_REPO
	manifest_game = "mongo-party-launcher"
	key_setting = "mongo_party/update/launcher_public_key"
	product = "Launcher"


func _process(delta: float) -> void:
	super(delta)
	if _has_lock and Time.get_ticks_msec() >= _next_beat:
		_beat()


func _exit_tree() -> void:
	_unlock()


# --- Quelle --------------------------------------------------------------------

func manifest_url() -> String:
	return package_url("", MANIFEST_FILE)


## Das Launcher-Release liegt immer unter dem festen Tag "latest".
func package_url(_version: String, file: String) -> String:
	return "https://github.com/%s/releases/download/latest/%s" % [repo, file]


func _missing_manifest_text(_redirects: int) -> String:
	return "Es gibt gerade keine Update-Informationen für den Launcher."


func installed_version() -> String:
	return launcher_version()


## Aus dem Godot-Editor heraus und als Sicherung gestartet nie sich selbst ersetzen.
func possible() -> bool:
	return OS.has_feature("template") and not platform_key().is_empty() and not _is_backup(_exe)


# --- Installation --------------------------------------------------------------

## Ersetzt diesen Launcher durch den aus dem Manifest und startet ihn. true = der neue läuft,
## dieser hier muss sich beenden. retry = auch ein schon gescheitertes Paket noch einmal.
func install(retry := false) -> bool:
	last_error = ""
	_cancelled = false
	if not possible() or not update_available():
		return _fail("Kein Launcher-Update verfügbar.")
	if not _lock():
		return false
	var ok: bool = await _replace(retry)
	_unlock()
	return ok


func _replace(retry: bool) -> bool:
	var version := latest_version()
	var entry: Dictionary = manifest["platforms"][platform_key()]
	var sha := str(entry["sha256"]).to_lower()
	var exe := str(entry["executable"])
	# Das Windows-Zip enthält einen Ordner.
	var folder := str(entry.get("folder", ""))
	if not folder.is_empty() and not _is_plain_file_name(folder):
		return _fail("Die Update-Informationen sind beschädigt.")
	if not retry and _read_line(ATTEMPT_FILE) == sha:
		return _fail("Launcher %s wurde hier schon einmal eingerichtet, aber dieser hier läuft noch. Schließe alle Launcher und starte neu, drücke „Erneut prüfen“ oder lade ihn selbst herunter." % version)
	var archive: String = await _download_package()
	if archive.is_empty():
		return false
	var staged := _work_dir.path_join("neu")
	var ok: bool = await _extract(archive, staged, folder.path_join(exe))
	DirAccess.remove_absolute(archive)
	if not ok:
		return false
	staged = staged.path_join(folder)
	if not _write_line(ATTEMPT_FILE, sha):
		return _fail("Die Datei konnte nicht gespeichert werden. Ist die Festplatte voll?")

	# Probelauf vor dem Tausch: Startet der neue hier überhaupt, und ist es die richtige Version?
	status_changed.emit("Prüfe Launcher %s ..." % version)
	var pid := OS.create_process(staged.path_join(exe), ["--headless", "--", "--selbsttest=" + version])
	ok = pid > 0 and await _wait_for(func() -> bool: return not OS.is_process_running(pid))
	var code := OS.get_process_exit_code(pid) if ok else -1
	# Windows: Godot hält den beendeten Probelauf offen, bis kill() ihn loslässt. Solange kann
	# seine Exe gesperrt sein. (Unter Linux nie: Die Prozess-ID kann schon neu vergeben sein.)
	if pid > 0 and (not ok or OS.get_name() == "Windows"):
		OS.kill(pid)
	if code != 0:
		push_warning("Probelauf: Prozess %d, Exit-Code %d" % [pid, code])
		return _fail("Der neue Launcher %s läuft auf diesem Rechner nicht. Der bisherige bleibt." % version)

	# Neue Datei -> Ziel, die Startdatei zuletzt. Hat der Spieler den Launcher umbenannt,
	# behält er den Namen.
	var files := {}
	for name in DirAccess.get_files_at(staged):
		var same := name.get_basename() == exe.get_basename()
		files[staged.path_join(name)] = _exe.get_basename() + "." + name.get_extension() if same \
				else _exe.get_base_dir().path_join(name)
	files.erase(staged.path_join(exe))
	files[staged.path_join(exe)] = _exe

	status_changed.emit("Starte Launcher %s ..." % version)
	if not _swap(files):
		return false
	DirAccess.remove_absolute(START_FILE)
	new_pid = OS.create_process(_exe, _start_arguments())
	var started := func() -> bool: return _read_line(START_FILE) == version
	await _wait_for(func() -> bool: return started.call() or new_pid <= 0 or not OS.is_process_running(new_pid))
	if started.call():
		return true
	if new_pid > 0:
		OS.kill(new_pid)
	_roll_back(files.values())
	return _fail("Der neue Launcher %s ist nicht gestartet. Der bisherige wurde wiederhergestellt." % version)


## Tauscht die Dateien ohne Pause. Reihenfolge so, dass nach einem Abbruch an jeder Stelle ein
## vollständiger Launcher da ist: das Original, der neue oder (Windows) die Sicherung.
## Nie steht eine neue Startdatei neben einer alten Pck oder umgekehrt.
func _swap(files: Dictionary) -> bool:
	for path: String in files.values():
		if FileAccess.file_exists(_backup_of(path)):
			return _fail("Ein anderer Launcher läuft noch. Schließe ihn und versuche es noch einmal.")
	var ok := true
	for path: String in files.values():
		# Windows sperrt die laufende Exe, erlaubt aber das Umbenennen.
		if path == _exe and _exe_is_locked():
			ok = ok and _move(path, _backup_of(path))
		elif FileAccess.file_exists(path):
			ok = ok and _copy(path, _backup_of(path))
	for source: String in files:
		ok = ok and _move(source, files[source])
	if not ok:
		_roll_back(files.values())
		return _fail("Der neue Launcher ließ sich nicht einrichten. Der bisherige bleibt.")
	return true


func _roll_back(paths: Array) -> void:
	if not FileAccess.file_exists(_backup_of(_exe)):
		# Die Startdatei wurde noch nicht angefasst, dann auch sonst nichts.
		_remove_backups()
		return
	if _exe_is_locked() and FileAccess.file_exists(_exe):
		# Die gescheiterte neue Exe ist oft noch kurz gesperrt: Löschen geht dann nicht, Umbenennen schon.
		_move(_exe, _work_dir.path_join("verworfen"))
	var ok := true
	for path: String in paths:
		if path != _exe and FileAccess.file_exists(_backup_of(path)):
			ok = _copy(_backup_of(path), path) and ok
	# Die Sicherung erst auflösen, wenn daneben alles wieder stimmt.
	if ok and _move(_backup_of(_exe), _exe):
		_remove_backups()


static func _exe_is_locked() -> bool:
	return OS.get_name() == "Windows"


## Verschiebt eine Datei. Virenscanner halten neue Dateien manchmal kurz fest.
static func _move(from: String, to: String) -> bool:
	for attempt in 10:
		if DirAccess.rename_absolute(from, to) == OK:
			return true
		OS.delay_msec(100)
	push_warning("Umbenennen fehlgeschlagen: %s -> %s" % [from, to])
	return false


## Kopiert eine Datei vollständig oder gar nicht (Festplatte voll).
static func _copy(from: String, to: String) -> bool:
	if DirAccess.copy_absolute(from, to) != OK or FileAccess.get_sha256(from) != FileAccess.get_sha256(to):
		DirAccess.remove_absolute(to)
		push_warning("Kopieren fehlgeschlagen: %s -> %s" % [from, to])
		return false
	_make_executable(to)
	return true


## Dieselben Startargumente für den neuen Launcher. --headless verschluckt Godot selbst.
static func _start_arguments() -> PackedStringArray:
	var args := OS.get_cmdline_args()
	if DisplayServer.get_name() == "headless":
		args.append("--headless")
	var user_args := OS.get_cmdline_user_args()
	if not user_args.is_empty():
		args.append("--")
		args.append_array(user_args)
	return args


## Wartet, bis condition wahr ist. false = Zeit abgelaufen.
func _wait_for(condition: Callable) -> bool:
	var end := Time.get_ticks_msec() + int(START_TIMEOUT_SEC * 1000)
	while not condition.call():
		if Time.get_ticks_msec() > end:
			return false
		await get_tree().create_timer(0.1).timeout
	return true


# --- Beim Start ----------------------------------------------------------------

## Meldet einem alten Launcher, dass der neue läuft, und räumt auf, sobald der alte weg ist.
func confirm_start() -> void:
	if not possible():
		return
	_write_line(START_FILE, launcher_version())
	_clean_up()
	get_tree().create_timer(5.0).timeout.connect(_clean_up)


## Läuft hier die Sicherung, weil ein Tausch mittendrin abbrach? Dann das Original
## wiederherstellen und starten. true = das Original läuft jetzt.
func restore_original() -> bool:
	if not OS.has_feature("template") or not _is_backup(_exe):
		return false
	var original := _original_of(_exe)
	if FileAccess.file_exists(original) or _is_locked():
		return false
	for path in _backups(original):
		if path != _exe:
			_copy(path, _original_of(path))
	var temp := original + ".tmp"
	return _copy(_exe, temp) and _move(temp, original) and OS.create_process(original, _start_arguments()) > 0


func _clean_up() -> void:
	if not possible() or _is_locked():
		return
	_remove_tree(_work_dir)
	_remove_backups()


# --- Sicherung und Sperre ------------------------------------------------------

## MongoPartyLauncher.exe -> MongoPartyLauncher.alt.exe
static func _backup_of(path: String) -> String:
	var extension := path.get_extension()
	return path.get_basename() + BACKUP + ("" if extension.is_empty() else "." + extension)


static func _original_of(backup: String) -> String:
	var extension := backup.get_extension()
	return backup.get_basename().trim_suffix(BACKUP) + ("" if extension.is_empty() else "." + extension)


static func _is_backup(path: String) -> bool:
	return path.get_basename().ends_with(BACKUP)


## Alle Sicherungen neben der Startdatei exe.
static func _backups(exe: String) -> Array[String]:
	var found: Array[String] = []
	for name in DirAccess.get_files_at(exe.get_base_dir()):
		if _is_backup(name) and name.begins_with(exe.get_file().get_basename() + "."):
			found.append(exe.get_base_dir().path_join(name))
	return found


func _remove_backups() -> void:
	for path in _backups(_exe):
		DirAccess.remove_absolute(path)


func _is_locked() -> bool:
	var beat := _work_dir.path_join("zeit")
	return FileAccess.file_exists(beat) \
			and absf(Time.get_unix_time_from_system() - FileAccess.get_modified_time(beat)) < LOCK_STALE_SEC


func _lock() -> bool:
	_clean_up()
	var err := DirAccess.make_dir_absolute(_work_dir)
	# Windows meldet auch fehlende Rechte als ERR_ALREADY_EXISTS, daher selbst nachsehen.
	if err != OK and DirAccess.dir_exists_absolute(_work_dir):
		return _fail("Ein anderer Launcher aktualisiert sich gerade.")
	_has_lock = err == OK
	if not _has_lock or not _beat() or not _can_write_files():
		_unlock()
		return _fail("Der Ordner des Launchers ist schreibgeschützt.")
	return true


## Darf der Launcher Dateien neben sich anlegen und löschen? Unter Windows ist das ein eigenes
## Recht: Einen Unterordner anlegen zu dürfen (_lock) heißt noch nichts. Heißt die Probe wie eine
## Sicherung, räumt _remove_backups() sie nach einem Absturz mit weg.
func _can_write_files() -> bool:
	var probe := _exe.get_basename() + ".probe" + BACKUP + ".tmp"
	return _write_line(probe, "") and DirAccess.remove_absolute(probe) == OK


func _beat() -> bool:
	_next_beat = Time.get_ticks_msec() + 5000
	return _write_line(_work_dir.path_join("zeit"), str(OS.get_process_id()))


func _unlock() -> void:
	if not _has_lock:
		return
	_has_lock = false
	# Eine eben beendete Exe gibt Windows manchmal erst nach einem Augenblick frei.
	for attempt in 20:
		_remove_tree(_work_dir)
		if not DirAccess.dir_exists_absolute(_work_dir):
			return
		OS.delay_msec(100)
	push_warning("Reste bleiben bis zum nächsten Start: " + _work_dir)


static func _read_line(path: String) -> String:
	return FileAccess.get_file_as_string(path).strip_edges() if FileAccess.file_exists(path) else ""


static func _write_line(path: String, text: String) -> bool:
	var file := FileAccess.open(path, FileAccess.WRITE)
	return file != null and file.store_string(text)
