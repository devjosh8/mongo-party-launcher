extends SceneTree
## Bedient die Oberfläche des Launchers ohne Fenster. Aufgerufen von run_tests.py.

func _init() -> void:
	_run.call_deferred()


func _run() -> void:
	var U = load("res://updater.gd")
	var base := "https://github.com/" + str(U.GAME_REPO) + "/releases/"
	for s in [base + "latest/download/manifest.json", base + "download/v1.0.0/a-b_1.zip",
			"https://release-assets.githubusercontent.com/x/y?sig=a%2Fb", "https://objects.githubusercontent.com/x"]:
		if not U.is_allowed_url(s):
			print("FALSCH erlaubte Adresse abgelehnt: ", s)
	for s in ["", "http://github.com/" + str(U.GAME_REPO) + "/releases/latest/download/manifest.json",
			"https://github.com/evil/mongo-party/releases/latest/download/manifest.json",
			"https://github.com.evil.example.org/" + str(U.GAME_REPO) + "/releases/latest/download/x",
			"https://github.com@evil.example.org/x", "https://evil.example.org/x?https://github.com/",
			"https://evilgithubusercontent.com/x", "https://a.githubusercontent.com.evil.example.org/x",
			"https://a.githubusercontent.com:444/x", "https://a.githubusercontent.com@evil.example.org/x",
			base + "download/../../../evil/x", base + "download/v1/a/b.zip", "/relativ", "file:///etc/passwd"]:
		if U.is_allowed_url(s):
			print("FALSCH fremde Adresse erlaubt: ", s)
	for s in ["1.2", "1.2.3.4", "+1.0.0", "1.0.0/..", "v1.0.0", ""]:
		if U.is_valid_version(s):
			print("FALSCH ungültige Version angenommen: ", s)
	for date in ["2020-01-03T00:00:00", "2041-01-03T00:00:00"]:
		if not "Uhr deines Rechners geht falsch (03.01.%s)" % date.left(4) in U._tls_help(Time.get_unix_time_from_datetime_string(date)):
			print("FALSCH falsche Uhr nicht genannt: ", date)
	if "geht falsch" in U._tls_help(Time.get_unix_time_from_datetime_string("2027-01-03T00:00:00")):
		print("FALSCH richtige Uhr bemängelt")
	print("REGELN geprüft")

	var scene: Node = load("res://launcher.tscn").instantiate()
	root.add_child(scene)
	await process_frame
	await create_timer(0.5).timeout
	while scene._busy:
		await create_timer(0.1).timeout
	print("START installiert=", scene._updater.installed_version(), " spielbar=", not scene._play_button.disabled)
	print("STATUS ", scene._status_label.text.replace("\n", " | "))
	await _play(scene)
	scene._launcher_hint = "kaputt"
	scene._set_result("Spiel ist da.", Color.WHITE)
	print("HINWEIS ", scene._status_label.text.replace("\n", " | "))
	print("ENDE")
	quit()


## Startet das (Test-)Spiel und wartet, bis es seine Argumente aufgeschrieben hat.
func _play(scene: Node) -> void:
	var file := OS.get_environment("GAME_ARGS_FILE")
	DirAccess.remove_absolute(file)
	var pid: int = scene._updater.launch()
	for i in 50:
		await create_timer(0.1).timeout
		if FileAccess.file_exists(file):
			break
	print("SPIEL pid=", pid > 0, " argumente=[", FileAccess.get_file_as_string(file).strip_edges(), "]")
