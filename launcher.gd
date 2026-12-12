extends Control
## Oberfläche des Launchers: bringt erst sich selbst auf den neuesten Stand (self_updater.gd),
## zeigt dann installierte und neueste Spielversion, installiert Updates (updater.gd) und
## startet das Spiel als eigenen Prozess.
##
## Updates kommen immer aus den GitHub-Releases des Launchers und des Spiels.
##
## Schalter: --auto-update prüft ohne Fenster, installiert bei Bedarf und beendet sich
## (Exit-Code 0 = alles gut, 1 = Fehler). --selbsttest=VERSION beendet sich sofort (0 = der
## Launcher läuft und hat diese Version); damit prüft ein alter Launcher den neuen.

const Updater := preload("res://updater.gd")
const SelfUpdater := preload("res://self_updater.gd")
const TITLE_FONT := preload("res://assets/LuckiestGuy-Regular.ttf")
const BACKGROUND := preload("res://assets/party.png")
const GOLD := Color(1.0, 0.82, 0.2)
const ERROR_COLOR := Color(1.0, 0.55, 0.5)
const OK_COLOR := Color(0.6, 1.0, 0.6)

var _updater: Updater
var _self_updater: SelfUpdater
## Warum sich der Launcher nicht aktualisieren konnte (leer = alles gut).
var _launcher_hint := ""
var _installed_label: Label
var _latest_label: Label
var _notes_label: Label
var _status_label: Label
var _progress: ProgressBar
var _progress_label: Label
var _play_button: Button
var _update_button: Button
var _retry_button: Button
var _cancel_button: Button
var _launcher_button: Button
var _busy := false


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--selbsttest="):
			get_tree().quit(0 if arg.get_slice("=", 1) == Updater.launcher_version() else 1)
			return
	_self_updater = SelfUpdater.new()
	if _self_updater.restore_original():
		_self_updater.free()
		get_tree().quit()
		return
	_updater = Updater.new()
	for updater: Updater in [_self_updater, _updater]:
		add_child(updater)
		updater.status_changed.connect(_set_status)
		updater.progress_changed.connect(_on_progress)
	_build_ui()
	get_window().title = "Mongo Party Launcher " + Updater.launcher_version()
	_self_updater.confirm_start.call_deferred()
	if "--auto-update" in OS.get_cmdline_user_args():
		_run_auto_update.call_deferred()
	else:
		_check_for_updates.call_deferred()


# --- Ablauf --------------------------------------------------------------------

func _check_for_updates(retry := false) -> void:
	_set_busy(true)
	_launcher_button.visible = false
	if await _update_launcher(retry):
		get_tree().quit()
		return
	var ok: bool = await _updater.check()
	_set_busy(false)
	_refresh_versions()
	if not ok:
		if _updater.manifest_too_new:
			_launcher_button.visible = true
		_show_offline_error()
		return
	var needed := _updater.required_launcher_version()
	if not needed.is_empty():
		_launcher_button.visible = true
		var text := "Dein Launcher ist zu alt (%s, nötig: %s). Lade bitte den neuen Launcher herunter." \
				% [Updater.launcher_version(), needed]
		if not _updater.installed_version().is_empty():
			text += " Die installierte Version kannst du trotzdem starten."
		_set_result(text, ERROR_COLOR)
		return
	if _updater.update_available():
		_install_update()
	else:
		_set_result("Du hast die neueste Version. Viel Spaß!", OK_COLOR)


## Bringt den Launcher selbst auf den neuesten Stand. true = ein neuer Launcher läuft jetzt,
## dieser muss sich beenden. Scheitert es, geht es immer normal mit dem Spiel weiter.
func _update_launcher(retry: bool) -> bool:
	_launcher_hint = ""
	if not _self_updater.possible():
		return false
	var ok: bool = await _self_updater.check()
	if ok and not _self_updater.update_available():
		return false
	if ok:
		_show_progress(true)
		ok = await _self_updater.install(retry)
		_show_progress(false)
		if ok:
			return true
	_launcher_hint = _self_updater.last_error
	_launcher_button.visible = not _self_updater.unreachable
	return false


func _install_update() -> void:
	_set_busy(true)
	_show_progress(true)
	var ok: bool = await _updater.install()
	_show_progress(false)
	_set_busy(false)
	_refresh_versions()
	if ok:
		_set_result("Version %s ist installiert. Viel Spaß!" % _updater.installed_version(), OK_COLOR)
	else:
		_show_offline_error()


func _show_offline_error() -> void:
	var text := _updater.last_error
	if _updater.installed_version().is_empty():
		text += "\nEs ist noch keine Spielversion installiert. Versuche es später noch einmal."
	else:
		text += "\nDu kannst die installierte Version %s trotzdem spielen." % _updater.installed_version()
	_set_result(text, ERROR_COLOR)


func _on_play_pressed() -> void:
	var pid := _updater.launch()
	if pid <= 0:
		_set_status(_updater.last_error, ERROR_COLOR)
		return
	_set_status("Mongo Party startet ...", OK_COLOR)
	_play_button.disabled = true
	await get_tree().create_timer(1.5).timeout
	get_tree().quit()


func _run_auto_update() -> void:
	print("Launcher %s, Quelle: %s" % [Updater.launcher_version(), Updater.GAME_REPO])
	print("Installiert: '%s'" % _updater.installed_version())
	if await _update_launcher(false):
		print("LAUNCHER-UPDATE OK: " + _self_updater.latest_version())
		# Das Spiel-Update macht der neue Launcher; sein Ergebnis ist auch unseres.
		while OS.is_process_running(_self_updater.new_pid):
			await get_tree().create_timer(0.1).timeout
		get_tree().quit(OS.get_process_exit_code(_self_updater.new_pid))
		return
	if not _launcher_hint.is_empty():
		print("LAUNCHER-UPDATE FEHLER: " + _launcher_hint)
	var ok: bool = await _updater.check()
	if ok and not _updater.required_launcher_version().is_empty():
		_updater.last_error = "Launcher zu alt, nötig: " + _updater.required_launcher_version()
		ok = false
	if ok and _updater.update_available():
		ok = await _updater.install()
	if ok:
		print("AUTO-UPDATE OK: installiert %s, neueste %s, ausführbar: %s" % [
				_updater.installed_version(), _updater.latest_version(),
				ProjectSettings.globalize_path(_updater._executable_of(_updater.installed_version()))])
	else:
		print("AUTO-UPDATE FEHLER: " + _updater.last_error)
	get_tree().quit(0 if ok else 1)


# --- Anzeige -------------------------------------------------------------------

func _refresh_versions() -> void:
	var installed := _updater.installed_version()
	_installed_label.text = "Installiert: " + (installed if not installed.is_empty() else "–")
	var latest := _updater.latest_version()
	_latest_label.text = "Neueste: " + (latest if not latest.is_empty() else "unbekannt")
	var notes := _updater.release_notes()
	_notes_label.text = notes
	_notes_label.get_parent().visible = not notes.is_empty()
	_play_button.disabled = _busy or installed.is_empty()
	_update_button.visible = not _busy and _updater.update_available() \
			and _updater.required_launcher_version().is_empty()


func _set_busy(busy: bool) -> void:
	_busy = busy
	_play_button.disabled = busy or _updater.installed_version().is_empty()
	_retry_button.disabled = busy
	if busy:
		_update_button.visible = false


func _set_status(text: String, color: Color = Color.WHITE) -> void:
	_status_label.text = text
	_status_label.add_theme_color_override("font_color", color)


## Ergebnis des Spiel-Updates, dazu der Hinweis, falls der Launcher sich nicht aktualisieren konnte.
func _set_result(text: String, color: Color) -> void:
	if not _launcher_hint.is_empty() and not _launcher_hint in text:
		text += "\nLauncher-Update nicht möglich: " + _launcher_hint
	_set_status(text, color)


func _show_progress(on: bool) -> void:
	_cancel_button.visible = on
	_progress.visible = on
	_progress_label.text = ""


func _on_progress(done: int, total: int) -> void:
	if total <= 0:
		_progress.max_value = 1.0
		_progress.value = 0.0
		_progress_label.text = "%.1f MB" % (done / 1048576.0)
		return
	_progress.max_value = total
	_progress.value = done
	if total > 100000:
		_progress_label.text = "%.1f / %.1f MB" % [done / 1048576.0, total / 1048576.0]
	else:
		_progress_label.text = "%d / %d Dateien" % [done, total]


func _build_ui() -> void:
	var bg := TextureRect.new()
	bg.texture = BACKGROUND
	bg.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	bg.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	bg.modulate = Color(0.6, 0.6, 0.68)
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(bg)

	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(center)
	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(520, 0)
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.1, 0.06, 0.18, 0.9)
	style.set_corner_radius_all(14)
	style.set_content_margin_all(26)
	style.border_color = Color(1.0, 0.82, 0.2, 0.5)
	style.set_border_width_all(2)
	panel.add_theme_stylebox_override("panel", style)
	center.add_child(panel)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 10)
	panel.add_child(box)

	var title := Label.new()
	title.text = "Mongo Party"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_override("font", TITLE_FONT)
	title.add_theme_font_size_override("font_size", 56)
	title.add_theme_color_override("font_color", GOLD)
	title.add_theme_color_override("font_outline_color", Color(0.16, 0.05, 0.3))
	title.add_theme_constant_override("outline_size", 14)
	box.add_child(title)

	var versions := HBoxContainer.new()
	versions.alignment = BoxContainer.ALIGNMENT_CENTER
	versions.add_theme_constant_override("separation", 40)
	box.add_child(versions)

	_installed_label = Label.new()
	_latest_label = Label.new()
	versions.add_child(_installed_label)
	versions.add_child(_latest_label)

	var notes_scroll := ScrollContainer.new()
	notes_scroll.custom_minimum_size = Vector2(0, 90)
	notes_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	notes_scroll.visible = false
	box.add_child(notes_scroll)
	_notes_label = Label.new()
	_notes_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_notes_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_notes_label.add_theme_color_override("font_color", Color(0.85, 0.85, 0.95))
	notes_scroll.add_child(_notes_label)

	_progress = ProgressBar.new()
	_progress.show_percentage = true
	_progress.custom_minimum_size = Vector2(0, 22)
	_progress.visible = false
	box.add_child(_progress)
	_progress_label = Label.new()
	_progress_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_progress_label.add_theme_font_size_override("font_size", 13)
	box.add_child(_progress_label)

	_status_label = Label.new()
	_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_status_label.custom_minimum_size = Vector2(0, 48)
	box.add_child(_status_label)

	_play_button = Button.new()
	_play_button.text = "Spielen"
	_play_button.custom_minimum_size = Vector2(0, 58)
	_play_button.add_theme_font_override("font", TITLE_FONT)
	_play_button.add_theme_font_size_override("font_size", 30)
	_play_button.pressed.connect(_on_play_pressed)
	box.add_child(_play_button)

	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.add_theme_constant_override("separation", 10)
	box.add_child(row)
	_update_button = Button.new()
	_update_button.text = "Aktualisieren"
	_update_button.visible = false
	_update_button.pressed.connect(_install_update)
	row.add_child(_update_button)
	_retry_button = Button.new()
	_retry_button.text = "Erneut prüfen"
	_retry_button.pressed.connect(_check_for_updates.bind(true))
	row.add_child(_retry_button)
	_cancel_button = Button.new()
	_cancel_button.text = "Abbrechen"
	_cancel_button.visible = false
	_cancel_button.pressed.connect(func() -> void:
		_self_updater.cancel()
		_updater.cancel())
	row.add_child(_cancel_button)
	_launcher_button = Button.new()
	_launcher_button.text = "Neuen Launcher herunterladen"
	_launcher_button.visible = false
	_launcher_button.pressed.connect(func() -> void: OS.shell_open(Updater.LAUNCHER_PAGE))
	row.add_child(_launcher_button)
	var quit := Button.new()
	quit.text = "Beenden"
	quit.pressed.connect(func() -> void: get_tree().quit())
	row.add_child(quit)

	var footer := Label.new()
	footer.text = "Launcher " + Updater.launcher_version()
	footer.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	footer.add_theme_font_size_override("font_size", 12)
	footer.add_theme_color_override("font_color", Color(1, 1, 1, 0.5))
	box.add_child(footer)
	_refresh_versions()
