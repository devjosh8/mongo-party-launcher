#!/usr/bin/env python3
"""Prüft den Launcher gegen ein nachgestelltes GitHub.   GODOT=/pfad/zu/godot tests/run_tests.py

Gebaut und getestet wird eine Kopie des Repos mit drei Änderungen: den Wegwerf-Zertifikaten,
dem Proxy des nachgestellten GitHub und Störungen auf Wunsch beim Selbst-Update (HOOKS).
Alles andere ist der echte Code.

--paket ORDNER legt dort alles ab, womit selbst_update.py unter Windows denselben
Durchlauf macht.
"""
import base64
import hashlib
import io
import json
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tests"))
import selbst_update  # noqa: E402
from fake_github import FakeGitHub  # noqa: E402

GODOT = os.environ.get("GODOT", "godot")
T = tempfile.mkdtemp(prefix="launcher-test-")
passed = failed = 0


def check(name, ok, detail=""):
    global passed, failed
    print("%s  %s" % ("PASS" if ok else "FAIL", name), flush=True)
    if ok:
        passed += 1
    else:
        failed += 1
        print("      " + str(detail).strip().replace("\n", "\n      "))


def sh(*cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def openssl(*args):
    subprocess.run(["openssl", *args], check=True, capture_output=True)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def patch(path, old, new):
    text = read(path)
    assert old in text, (path, old)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text.replace(old, new))


# --- Vorbereitung ----------------------------------------------------------------
def make_keys():
    # key: Spiel-Releases, launcher: Launcher-Releases (eigenes Paar), evil: fremd
    for name in ("key", "launcher", "evil"):
        openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:3072", "-out", "%s/%s.pem" % (T, name))
    openssl("pkey", "-in", T + "/key.pem", "-pubout", "-out", T + "/pub.pem")
    openssl("pkey", "-in", T + "/launcher.pem", "-pubout", "-out", T + "/launcher-pub.pem")
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=Test-CA",
            "-keyout", T + "/ca.key", "-out", T + "/ca.crt")
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=github.com", "-keyout", T + "/tls.key", "-out", T + "/tls.csr")
    with open(T + "/san", "w") as f:
        f.write("subjectAltName=DNS:github.com,DNS:release-assets.githubusercontent.com,DNS:evil.example.org")
    openssl("x509", "-req", "-days", "2", "-in", T + "/tls.csr", "-CA", T + "/ca.crt", "-CAkey", T + "/ca.key",
            "-CAcreateserial", "-extfile", T + "/san", "-out", T + "/tls.crt")
    # Für certificates(): "paket" steckt nur im Zertifikatspaket des Launchers, "fremd" nirgends
    for ca in ("paket", "fremd"):
        openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=CA " + ca,
                "-keyout", "%s/ca-%s.key" % (T, ca), "-out", "%s/ca-%s.crt" % (T, ca))
    with open(T + "/san-falsch", "w") as f:
        f.write("subjectAltName=DNS:evil.example.org")
    # Abgelaufen: OpenSSL bis 3.x mit -days -1, ab 4 nur noch mit festen Daten (die 3.0 nicht kennt)
    expired = ["-not_before", "20200101000000Z", "-not_after", "20200102000000Z"]
    for name, ca, days, san in (("paket", "paket", ["-days", "2"], "san"), ("fremd", "fremd", ["-days", "2"], "san"),
                                ("name", "paket", ["-days", "2"], "san-falsch"), ("abgelaufen", "paket", ["-days", "-1"], "san")):
        args = ["x509", "-req", "-in", T + "/tls.csr", "-CA", "%s/ca-%s.crt" % (T, ca), "-CAkey", "%s/ca-%s.key" % (T, ca),
                "-CAcreateserial", "-extfile", "%s/%s" % (T, san), "-out", "%s/tls-%s.crt" % (T, name)]
        try:
            openssl(*args, *days)
        except subprocess.CalledProcessError:
            if name != "abgelaufen":
                raise
            openssl(*args, *expired)


def envelope(data, key="key"):
    """Signiertes Manifest."""
    sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", "%s/%s.pem" % (T, key), "-binary"],
                         input=data.encode(), capture_output=True, check=True).stdout
    return json.dumps({"format": 2, "data": data, "signature": base64.b64encode(sig).decode()}).encode()


GAME = b'#!/bin/sh\nprintf "%s" "$*" > "$GAME_ARGS_FILE"\n'


def release(gh, version, tag=None, key="key", entry=None, meta=None, tamper=None, drop=(), zip_names=None):
    """Legt ein Release im nachgestellten GitHub an und macht es zum neuesten."""
    files, platforms = {}, {}
    for name, exe in (("linux", "MongoParty.x86_64"), ("windows", "MongoParty.exe")):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr(exe, GAME + version.encode())
            z.writestr("daten.bin", os.urandom(200000))
            for extra in zip_names or ():
                z.writestr(extra, b"x")
        data = buf.getvalue()
        file = "MongoParty-%s-%s.zip" % (version, name)
        files[file] = data
        platforms[name] = {"file": file, "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                           "executable": exe, **(entry or {})}
    data = json.dumps({"format": 2, "game": "mongo-party", "version": version, "notes": "Grüße",
                       "min_launcher_version": "1.1.0", "game_port": 7777, "platforms": platforms, **(meta or {})})
    files["manifest.json"] = envelope(data, key)
    if tamper:
        tamper(files)
    for name in drop:
        del files[name]
    tag = tag or "v" + version
    gh.releases[tag] = files
    gh.latest = tag
    return files


def static_checks():
    workflow = read(ROOT + "/.github/workflows/release.yml")
    tests = read(ROOT + "/.github/workflows/test.yml")
    for tool in ("build_launcher.sh", "sign_launcher.sh"):
        check("Bash-Syntax " + tool, sh("bash", "-n", ROOT + "/tools/" + tool).returncode == 0)
    steps = ["tools/sign_launcher.sh", "delete-asset latest manifest.json", "git push -f origin",
             "upload latest build/MongoPartyLauncher-Linux.zip", "upload latest build/manifest.json"]
    places = [workflow.find(x) for x in steps]
    check("Workflow: erst signieren, dann altes Manifest weg, Zips, neues Manifest zuletzt",
          -1 not in places and places == sorted(places), places)
    check("Test-Workflow nur mit Leserechten, ohne Secrets und Release",
          "permissions:\n  contents: read\n" in tests and tests.count("permissions:") == 1
          and not re.search(r"secrets\.|push:|gh release|write", tests))
    check("Workflow ruft build_launcher.sh, beide Schlüssel nur aus Variablen",
          "tools/build_launcher.sh --public-key" in workflow and "--launcher-key" in workflow
          and "vars.LAUNCHER_PUBLIC_KEY" in workflow and "vars.LAUNCHER_SELF_PUBLIC_KEY" in workflow)
    check("Workflow kennt nur den Launcher-Schlüssel als Secret, nie den des Spiels",
          re.findall(r"secrets\.\w+", workflow) == ["secrets.LAUNCHER_RELEASE_KEY"])
    check("LICENSE ist MIT mit beiden Namen", "Josh (devjosh8) und Niklas Mennigen" in read(ROOT + "/LICENSE"))
    check("project.godot im Repo ohne Schlüssel", "BEGIN" not in read(ROOT + "/project.godot"))
    files = sh("git", "ls-files", "-co", "--exclude-standard", cwd=ROOT).stdout.split("\n")
    bad = re.compile(r"-----BEGIN [A-Z ]*PRIVATE|ghp_|github_pat_|@gmail|\b(?!203\.0\.113\.|127\.0\.0\.1\b)(?:\d{1,3}\.){3}\d{1,3}\b")
    hits = []
    for f in files:
        if f and f.endswith((".gd", ".sh", ".py", ".md", ".yml", ".cfg", ".godot", ".tscn", ".gitignore")) \
                and os.path.isfile(os.path.join(ROOT, f)) and f not in ("tests/run_tests.py", "tests/ui_test.gd"):
            hits += ["%s: %s" % (f, m) for m in bad.findall(read(os.path.join(ROOT, f)))]
    check("keine Schlüssel, Zugangsdaten oder echten Adressen im Repo", not hits, hits)


# Störungen im Selbst-Update über Umgebungsvariablen, nur im Testbau (siehe selbst_update.py):
# LAUNCHER_TEST_TAUSCH=kill:N/fail:N stört den N-ten Schritt des Tauschs (Abbruch/Fehlschlag),
# LAUNCHER_TEST_VERSION + LAUNCHER_TEST_START stören Probelauf oder Start genau dieser Version.
HOOKS = """

static var _test_steps := 0


static func _test_step() -> bool:
	_test_steps += 1
	if OS.get_environment("LAUNCHER_TEST_TAUSCH") == "kill:%d" % _test_steps:
		OS.kill(OS.get_process_id())
	return OS.get_environment("LAUNCHER_TEST_TAUSCH") != "fail:%d" % _test_steps
"""
START_HOOK = """func _ready() -> void:
	if OS.get_environment("LAUNCHER_TEST_VERSION") == Updater.launcher_version():
		var probe := "--selbsttest" in " ".join(OS.get_cmdline_user_args())
		if OS.get_environment("LAUNCHER_TEST_START") == ("probelauf" if probe else "absturz"):
			get_tree().quit(1)
			return
		if OS.get_environment("LAUNCHER_TEST_START") == "haengt" and not probe:
			return
"""


def build(gh):
    src = T + "/repo"
    for f in sh("git", "ls-files", "-co", "--exclude-standard", cwd=ROOT).stdout.split("\n"):
        if f and os.path.isfile(os.path.join(ROOT, f)):
            os.makedirs(os.path.dirname(os.path.join(src, f)), exist_ok=True)
            shutil.copy2(os.path.join(ROOT, f), os.path.join(src, f))
    shutil.copy(T + "/ca.crt", src + "/test_ca.crt")
    patch(src + "/updater.gd", "	add_child(_http)\n",
          "	add_child(_http)\n	_http.set_https_proxy(\"127.0.0.1\", int(OS.get_environment(\"LAUNCHER_TEST_PORT\")))\n")
    os.environ["LAUNCHER_TEST_PORT"] = str(gh.port)
    for head in ("static func _move(from: String, to: String) -> bool:\n", "static func _copy(from: String, to: String) -> bool:\n"):
        patch(src + "/self_updater.gd", head, head + "	if not _test_step():\n		return false\n")
    patch(src + "/self_updater.gd", "START_TIMEOUT_SEC := 60.0", "START_TIMEOUT_SEC := 30.0")
    with open(src + "/self_updater.gd", "a", encoding="utf-8") as f:
        f.write(HOOKS)
    patch(src + "/launcher.gd", "func _ready() -> void:\n", START_HOOK)
    patch(src + "/project.godot", "[rendering]",
          '[network]\n\ntls/certificate_bundle_override="res://test_ca.crt"\n\n[rendering]')
    patch(src + "/export_presets.cfg", 'include_filter="', 'include_filter="test_ca.crt, ')
    with open(src + "/assets/ca-bundle.crt", "a", encoding="utf-8") as f:
        f.write(read(T + "/ca-paket.crt"))
    tool = src + "/tools/build_launcher.sh"
    r = sh(tool, "--public-key", T + "/key.pem", "--launcher-key", T + "/launcher-pub.pem")
    check("privater Schlüssel beim Bauen abgelehnt", r.returncode != 0 and "kein öffentlicher Schlüssel" in r.stderr, r.stderr)
    r = sh(tool, "--public-key", T + "/pub.pem", "--launcher-key", T + "/launcher.pem")
    check("privater Launcher-Schlüssel beim Bauen abgelehnt", r.returncode != 0 and "kein öffentlicher Schlüssel" in r.stderr, r.stderr)
    r = sh(tool)
    check("Bauen ohne Schlüssel abgelehnt", r.returncode != 0, r.stdout)
    r = sh(tool, "--public-key", T + "/pub.pem")
    check("Bauen ohne Launcher-Schlüssel abgelehnt", r.returncode != 0 and "--launcher-key" in r.stderr, r.stderr)
    r = sh(tool, "--public-key", T + "/pub.pem", "--launcher-key", T + "/pub.pem")
    check("Bauen mit demselben Schlüssel für Spiel und Launcher abgelehnt",
          r.returncode != 0 and "verschiedene Schlüssel" in r.stderr, r.stderr)
    r = sh(tool, "--public-key", T + "/pub.pem", "--launcher-key", T + "/launcher-pub.pem")
    zips = [src + "/build/MongoPartyLauncher-%s.zip" % p for p in ("Linux", "Windows")]
    check("Launcher gebaut (Linux und Windows)", r.returncode == 0 and all(map(os.path.isfile, zips)), r.stdout + r.stderr)
    with zipfile.ZipFile(zips[0]) as z:
        z.extractall(T + "/L")
    os.chmod(T + "/L/MongoPartyLauncher.x86_64", 0o755)
    with zipfile.ZipFile(zips[1]) as z:
        check("Windows-Zip: Exe und Pck", sorted(map(os.path.basename, z.namelist())) == ["MongoPartyLauncher.exe", "MongoPartyLauncher.pck"])
    r = sh(sys.executable, ROOT + "/tools/icon_pruefen.py", src + "/build/windows/MongoPartyLauncher.exe", ROOT + "/icon.ico")
    check("Windows-Exe trägt das Icon", r.returncode == 0, r.stderr)
    with open(src + "/build/windows/MongoPartyLauncher.pck", "rb") as pck, open(ROOT + "/icon.ico", "rb") as ico:
        content = pck.read()
        check("Icon für Fenster und Taskleiste liegt im Pck", ico.read() in content)
    with open(T + "/L/MongoPartyLauncher.x86_64", "rb") as exe, open(src + "/assets/ca-bundle.crt", "rb") as crt:
        bundle = crt.read()
        check("Zertifikatspaket vollständig im Windows- und im Linux-Paket", bundle in content and bundle in exe.read())
    check("project.godot der Quelle bleibt ohne Schlüssel", "BEGIN" not in read(src + "/project.godot"))


class Player:
    """Ein Spieler mit eigenem Datenordner."""
    def __init__(self, name):
        self.home = "%s/%s" % (T, name)
        self.dir = self.home + "/MongoPartyLauncher"
        os.makedirs(self.dir)

    def env(self):
        return {**os.environ, "XDG_DATA_HOME": self.home, "XDG_CONFIG_HOME": T + "/config",
                "GAME_ARGS_FILE": self.home + "/args"}

    def run(self, *args):
        r = sh(T + "/L/MongoPartyLauncher.x86_64", "--headless", "--", *args, "--auto-update", env=self.env(), timeout=120)
        self.out, self.code = r.stdout + r.stderr, r.returncode
        return self

    def cfg(self, key):
        path = self.dir + "/launcher.cfg"
        m = re.search(r'^%s="?([^"\n]*)"?$' % re.escape(key), read(path), re.M) if os.path.exists(path) else None
        return m.group(1) if m else ""

    def ok(self, text):
        return self.code == 0 and "AUTO-UPDATE OK: " + text in self.out

    def error(self, text, still):
        """Fehler mit dieser Meldung, installiert bleibt still, keine Reste."""
        line = [x for x in self.out.split("\n") if x.startswith("AUTO-UPDATE FEHLER")]
        rest = [f for f in os.listdir(self.dir + "/downloads")] if os.path.isdir(self.dir + "/downloads") else []
        tmp = [d for d in os.listdir(self.dir + "/versions") if d.endswith(".tmp")] if os.path.isdir(self.dir + "/versions") else []
        return self.code == 1 and bool(line) and text in line[0] and self.cfg("current") == still and not rest and not tmp \
            and (not still or os.path.isfile("%s/versions/%s/MongoParty.x86_64" % (self.dir, still)))


def bump(version):
    head, _, last = version.rpartition(".")
    return "%s.%d" % (head, int(last) + 1)


def package(folder):
    """Baut die nächste Launcher-Version dazu und legt alles für selbst_update.py in folder ab."""
    src = T + "/repo"
    old = re.search(r'config/version="([0-9.]+)"', read(src + "/project.godot")).group(1)
    new = bump(old)
    zips = ["MongoPartyLauncher-Linux.zip", "MongoPartyLauncher-Windows.zip"]
    os.makedirs(folder + "/launcher")
    for name in zips:
        shutil.copy(src + "/build/" + name, "%s/alt-%s" % (folder, name))
    patch(src + "/project.godot", 'config/version="%s"' % old, 'config/version="%s"' % new)
    r = sh(src + "/tools/build_launcher.sh", "--public-key", T + "/pub.pem", "--launcher-key", T + "/launcher-pub.pem")
    check("Launcher %s als Update gebaut" % new, r.returncode == 0, r.stdout + r.stderr)

    def sign(key):
        return sh(src + "/tools/sign_launcher.sh", env={**os.environ, "LAUNCHER_KEY": T + "/%s.pem" % key})
    r = sign("evil")
    check("Signieren mit fremdem Schlüssel bricht ab", r.returncode != 0 and "passt nicht" in r.stderr
          and not os.path.exists(src + "/build/manifest.json"), r.stderr)
    r = sign("key")
    check("Signieren mit dem Schlüssel des Spiels bricht ab", r.returncode != 0 and "Schlüssel des Spiels" in r.stderr
          and not os.path.exists(src + "/build/manifest.json"), r.stderr)
    r = sign("launcher-pub")
    check("Signieren mit öffentlichem Schlüssel bricht ab", r.returncode != 0, r.stderr)
    r = sign("launcher")
    check("Launcher-Manifest signiert, kein Schlüssel darin", r.returncode == 0
          and "KEY" not in read(src + "/build/manifest.json"), r.stdout + r.stderr)
    for name in zips + ["manifest.json"]:
        shutil.copy(src + "/build/" + name, folder + "/launcher")
    patch(src + "/project.godot", 'config/version="%s"' % new, 'config/version="%s"' % old)

    game = FakeGitHub(T + "/tls.crt", T + "/tls.key")
    game.stop()
    for name, meta in (("spiel", {}), ("spiel-zu-neu", {"format": 3})):
        os.makedirs("%s/%s" % (folder, name))
        for file, data in release(game, "1.0.0", meta=meta).items():
            with open("%s/%s/%s" % (folder, name, file), "wb") as f:
                f.write(data)
    for name in ("tls.crt", "tls.key"):
        shutil.copy(T + "/" + name, folder)
    with open(folder + "/versionen.json", "w") as f:
        json.dump([old, new], f)


def two_files(folder):
    """Dasselbe noch einmal wie unter Windows: Exe und Pck getrennt, die laufende Exe gilt als gesperrt."""
    src = T + "/repo"
    with open(src + "/export_presets.cfg", encoding="utf-8") as f:
        text = f.read()
    with open(src + "/export_presets.cfg", "w", encoding="utf-8") as f:
        f.write(text.replace("embed_pck=true", "embed_pck=false"))
    patch(src + "/tools/build_launcher.sh", '-Linux.zip" "$OUT/linux/MongoPartyLauncher.x86_64"',
          '-Linux.zip" "$OUT/linux/MongoPartyLauncher.x86_64" "$OUT/linux/MongoPartyLauncher.pck"')
    patch(src + "/self_updater.gd", 'return OS.get_name() == "Windows"', "return true")
    # Windows kann eine Exe, die eben noch lief, nicht löschen und damit auch nicht ersetzen.
    patch(src + "/self_updater.gd", "	for attempt in 10:\n",
          '	if to.ends_with("Launcher.x86_64") and FileAccess.file_exists(to):\n		return false\n	for attempt in 10:\n')
    r = sh(src + "/tools/build_launcher.sh", "--public-key", T + "/pub.pem", "--launcher-key", T + "/launcher-pub.pem")
    check("Launcher mit getrennter Pck gebaut", r.returncode == 0, r.stdout + r.stderr)
    package(folder)


def launcher_release(gh, version, meta=None, entry=None, key="launcher", tamper=None):
    """Launcher-Release mit einem Paket, das nie eingerichtet werden darf."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("MongoPartyLauncher.x86_64", b"#!/bin/sh\nexit 1\n")
        z.writestr("fuellung", os.urandom(200000))
    name, data = "MongoPartyLauncher-Linux.zip", buf.getvalue()
    gh.launcher = {name: data, "manifest.json": envelope(json.dumps({
        "format": 2, "game": "mongo-party-launcher", "version": version, "platforms": {"linux": {
            "file": name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
            "executable": "MongoPartyLauncher.x86_64", **(entry or {})}}, **(meta or {})}), key)}
    if tamper:
        tamper(gh.launcher)


def launcher_refused(gh):
    """Jedes abgelehnte Launcher-Update: Der Launcher bleibt, das Spiel-Update läuft normal weiter."""
    release(gh, "1.0.0")
    exe = T + "/L/MongoPartyLauncher.x86_64"
    with open(exe, "rb") as f:
        before = f.read()
    current = re.search(r'config/version="([0-9.]+)"', read(T + "/repo/project.godot")).group(1)
    n = [0]

    def case(name, text, loaded=False):
        n[0] += 1
        p = Player("ab%d" % n[0])
        gh.log.clear()
        p.run()
        hint = [x for x in p.out.split("\n") if x.startswith("LAUNCHER-UPDATE FEHLER")]
        with open(exe, "rb") as f:
            same = f.read() == before
        check("Launcher-Update, " + name, p.ok("installiert 1.0.0") and same and sorted(os.listdir(T + "/L")) == [os.path.basename(exe)]
              and (len(hint) == 1 and text in hint[0] if text else not hint)
              and loaded == any("Launcher-Linux.zip" in x for x in gh.log), p.out + "\n".join(gh.log))
        return p

    gh.launcher = {}
    case("kein Manifest (404): Hinweis, Spiel geht", "keine Update-Informationen für den Launcher")
    first = [x for x in gh.log if "manifest.json" in x]
    check("erst der Launcher, dann das Spiel geprüft", "/mongo-party-launcher/" in first[0] and "/mongo-party/" in first[1], gh.log)
    head, _, last = current.partition(".")
    for version in (current, "%d.9.9" % (int(head) - 1)):
        launcher_release(gh, version)
        case("gleiche oder ältere Version %s: nichts geladen" % version, "")
    launcher_release(gh, "9.0.0")
    for mode, text, loaded in (("launcher-503", "Störung", False), ("launcher-fremd", "unerwartete Adresse", False),
                               ("launcher-spiel-repo", "unerwartete Adresse", False), ("launcher-abbruch", "Keine Verbindung", True)):
        gh.mode = mode
        case("Störung „%s“" % mode, text, loaded)
        check("  fremde Adresse nie angefragt", not any("evil" in x for x in gh.log), gh.log)
    gh.mode = ""
    launcher_release(gh, "9.0.0", key="evil")
    case("falsche Unterschrift", "nicht korrekt signiert")
    launcher_release(gh, "9.0.0", key="key")
    case("mit dem Schlüssel des Spiels signiert", "nicht korrekt signiert")
    launcher_release(gh, "9.0.0", tamper=lambda f: f.update({"manifest.json": f["manifest.json"].replace(b"9.0.0", b"9.0.1")}))
    case("nachträglich verändertes Manifest", "nicht korrekt signiert")
    launcher_release(gh, "9.0.0", tamper=lambda f: f.update({"manifest.json": b"<html>"}))
    case("unlesbares Manifest", "beschädigt")
    launcher_release(gh, "9.0.0", entry={"sha256": "0" * 64})
    case("falsche Prüfsumme", "Prüfsumme stimmt nicht", True)
    launcher_release(gh, "9.0.0", entry={"size": 300000})
    case("falsche Größe", "Prüfsumme stimmt nicht", True)
    launcher_release(gh, "9.0.0", entry={"size": 1000})
    case("mehr Daten als angekündigt", "mehr Daten als angekündigt", True)
    launcher_release(gh, "9.0.0", tamper=lambda f: f.pop("MongoPartyLauncher-Linux.zip"))
    case("Paket fehlt (Release wird gerade erneuert)", "unvollständig", True)
    launcher_release(gh, "9.0.0", meta={"game": "mongo-party"})
    case("Spiel-Manifest statt Launcher-Manifest", "passen nicht")
    launcher_release(gh, "9.0.0", meta={"format": 3})
    case("zu neues Manifest-Format", "zu neu für diesen Launcher")
    for file in ("https://evil.example.org/x.zip", "../../v1/x.zip"):
        launcher_release(gh, "9.0.0", entry={"file": file})
        case("Adresse außerhalb des Releases: " + file, "außerhalb des Releases")
    launcher_release(gh, "9.0.0", entry={"folder": "../x"})
    case("Ordner mit Pfad", "beschädigt")
    launcher_release(gh, "9.0.0", entry={"executable": "fehlt"})
    case("Startdatei fehlt im Paket", "Im Paket fehlt", True)
    launcher_release(gh, "9.0.0")
    p = case("neuer Launcher läuft hier nicht (Probelauf)", "läuft auf diesem Rechner nicht", True)
    gh.log.clear()
    p.run()
    check("  danach keine Schleife: dasselbe Paket nicht noch einmal geladen", p.ok("installiert 1.0.0")
          and not any(".zip" in x for x in gh.log), p.out)
    launcher_release(gh, "9.0.0")
    gh.log.clear()
    p.run()
    check("  ein neues Paket wird wieder versucht", any("Launcher-Linux.zip" in x for x in gh.log), p.out)
    gh.launcher = {}
    release(gh, "1.1.0", meta={"game": "mongo-party-launcher"})
    check("Launcher-Manifest statt Spiel-Manifest abgelehnt", p.run().error("passen nicht", "1.0.0"), p.out)
    release(gh, "1.1.0", key="launcher")
    check("Spiel-Release mit dem Launcher-Schlüssel signiert abgelehnt", p.run().error("nicht korrekt signiert", "1.0.0"), p.out)


def online(gh):
    p = Player("p1")
    check("kein Release: verständliche Meldung", p.run().error("noch kein veröffentlichtes Spiel", ""), p.out)

    release(gh, "1.0.0")
    gh.log.clear()
    p.run()
    check("Erstinstallation", p.ok("installiert 1.0.0, neueste 1.0.0"), p.out)
    check("geladen über GitHub und dessen Ablage (Weiterleitungen)",
          any(x.startswith("github.com") and "latest/download/manifest.json" in x for x in gh.log)
          and any(x.startswith("release-assets.githubusercontent.com") and x.split("?")[0].endswith("MongoParty-1.0.0-linux.zip") for x in gh.log), gh.log)
    check("nur das Paket für dieses System geladen", not any("windows" in x for x in gh.log), gh.log)
    gh.log.clear()
    p.run()
    check("kein unnötiger Download", p.ok("installiert 1.0.0") and not any(".zip" in x for x in gh.log), p.out)

    release(gh, "1.1.0")
    p.run()
    check("Update 1.0.0 -> 1.1.0, vorherige bleibt", p.ok("installiert 1.1.0") and p.cfg("previous") == "1.0.0"
          and sorted(os.listdir(p.dir + "/versions")) == ["1.0.0", "1.1.0"], p.out)
    gh.latest = "v1.0.0"
    p.run()
    check("älteres Release: kein Downgrade", p.ok("installiert 1.1.0, neueste 1.0.0") and p.cfg("current") == "1.1.0", p.out)

    # Störungen: jedes Mal bleibt 1.1.0 installiert
    release(gh, "1.2.0")
    for mode, text in (("403", "keine weiteren Anfragen"), ("429", "keine weiteren Anfragen"), ("503", "Störung"),
                       ("http", "unerwartete Adresse"), ("fremd", "unerwartete Adresse"), ("anderes-repo", "unerwartete Adresse"),
                       ("schleife", "leitet zu oft weiter"), ("paket-429", "keine weiteren Anfragen"),
                       ("paket-fremd", "unerwartete Adresse"), ("paket-abbruch", "Keine Verbindung zu GitHub")):
        gh.mode = mode
        gh.log.clear()
        p.run()
        check("Störung „%s“: Meldung, 1.1.0 bleibt" % mode, p.error(text, "1.1.0"), p.out)
        if mode in ("http", "fremd", "paket-fremd"):
            check("  fremde/unverschlüsselte Adresse nie angefragt (%s)" % mode,
                  not any("evil" in x or x.startswith("KLARTEXT") for x in gh.log), gh.log)
    gh.mode = ""

    release(gh, "1.2.0", drop=["manifest.json"])
    check("Release ohne manifest.json", p.run().error("unvollständig (manifest.json fehlt)", "1.1.0"), p.out)
    release(gh, "1.2.0", drop=["MongoParty-1.2.0-linux.zip"])
    check("Release ohne Linux-Paket", p.run().error("unvollständig (MongoParty-1.2.0-linux.zip fehlt)", "1.1.0"), p.out)
    release(gh, "1.2.0", tag="v9.9.9")
    check("Tag passt nicht zur signierten Version", p.run().error("unvollständig", "1.1.0"), p.out)
    release(gh, "1.2.0", meta={"platforms": {}})
    check("Manifest ohne Linux", p.run().error("keine Spielversion für Linux", "1.1.0"), p.out)

    release(gh, "1.2.0", key="evil")
    check("falsche Unterschrift abgelehnt", p.run().error("nicht korrekt signiert", "1.1.0"), p.out)

    def edit(files):
        files["manifest.json"] = files["manifest.json"].replace(b"1.2.0", b"1.3.0")
    release(gh, "1.2.0", tamper=edit)
    check("nachträglich verändertes Manifest abgelehnt", p.run().error("nicht korrekt signiert", "1.1.0"), p.out)

    def garbage(files):
        files["manifest.json"] = b"<html>"
    release(gh, "1.2.0", tamper=garbage)
    check("unlesbares Manifest abgelehnt", p.run().error("beschädigt", "1.1.0"), p.out)

    def big(files):
        files["manifest.json"] = b" " * (300 * 1024)
    release(gh, "1.2.0", tamper=big)
    check("riesiges Manifest abgebrochen", p.run().error("mehr Daten als angekündigt", "1.1.0"), p.out)

    def flip(files):
        b = bytearray(files["MongoParty-1.2.0-linux.zip"])
        b[len(b) // 2] ^= 0xFF
        files["MongoParty-1.2.0-linux.zip"] = bytes(b)
    release(gh, "1.2.0", tamper=flip)
    check("verändertes Paket: SHA-256 abgelehnt", p.run().error("Prüfsumme stimmt nicht", "1.1.0"), p.out)

    def grow(files):
        files["MongoParty-1.2.0-linux.zip"] += b"x"
    release(gh, "1.2.0", tamper=grow)
    check("zu großes Paket abgebrochen", p.run().error("mehr Daten als angekündigt", "1.1.0"), p.out)

    for file in ("https://evil.example.org/x.zip", "../../../../evil/x/releases/download/v1/x.zip", "//evil.example.org/x.zip",
                 "v1.0.0/MongoParty-1.0.0-linux.zip", "x.zip?y"):
        release(gh, "1.2.0", entry={"file": file})
        gh.log.clear()
        check("Paket-Adresse außerhalb des Releases abgelehnt: " + file,
              p.run().error("außerhalb des Releases", "1.1.0") and not any(".zip" in x for x in gh.log), p.out)
    release(gh, "1.2.0", entry={"size": 0})
    check("Paket ohne Größe abgelehnt", p.run().error("beschädigt", "1.1.0"), p.out)
    release(gh, "1.2.0", entry={"executable": "../MongoParty.x86_64"})
    check("Startdatei mit Pfad abgelehnt", p.run().error("beschädigt", "1.1.0"), p.out)
    release(gh, "1.2.0", zip_names=["../../boese"])
    check("Zip-Eintrag außerhalb des Zielordners abgelehnt", p.run().error("ungültigen Dateipfad", "1.1.0"), p.out)
    release(gh, "1.2.0", meta={"game": "anderes"})
    check("Manifest eines anderen Spiels abgelehnt", p.run().error("passen nicht", "1.1.0"), p.out)
    release(gh, "1.2.0", meta={"format": 3})
    check("neueres Manifest-Format: neuer Launcher verlangt", p.run().error("zu neu für diesen Launcher", "1.1.0"), p.out)
    release(gh, "1.2.0", meta={"min_launcher_version": "9.0.0"})
    check("Launcher zu alt: Meldung", p.run().error("Launcher zu alt", "1.1.0"), p.out)

    release(gh, "1.2.0")
    check("danach normales Update auf 1.2.0", p.run().ok("installiert 1.2.0"), p.out)

    # Bestehende Installation des alten Launchers (Download-Server) wechselt
    q = Player("alt")
    os.makedirs(q.dir + "/versions/1.0.0")
    with open(q.dir + "/versions/1.0.0/MongoParty.x86_64", "wb") as f:
        f.write(GAME)
    with open(q.dir + "/launcher.cfg", "w") as f:
        f.write('[server]\n\naddress="203.0.113.9:8765"\ngame_port=7777\n\n[install]\n\ncurrent="1.0.0"\n\n[executables]\n\n1.0.0="MongoParty.x86_64"\n')
    gh.log.clear()
    q.run()
    check("alte Installation wechselt auf GitHub und aktualisiert", q.ok("installiert 1.2.0") and q.cfg("previous") == "1.0.0", q.out)
    check("alte Serveradresse stört nicht, alter Server nie angefragt",
          "SCRIPT ERROR" not in q.out and not any("203.0" in x for x in gh.log), q.out)
    return p


def certificates(gh):
    """Zertifikate: zweiter Versuch mit dem Paket des Launchers, mehr nicht."""
    def context(name):
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain("%s/tls-%s.crt" % (T, name), T + "/tls.key")
        return tls

    def start(name, cert="", hosts=("github.com", "release-assets.githubusercontent.com")):
        gh.bad_tls = {host: context(cert) for host in hosts} if cert else {}
        gh.log.clear()
        gh.connections.clear()
        return Player("tls-" + name).run()

    launcher_release(gh, "9.0.0")   # wird geladen und scheitert erst im Probelauf
    release(gh, "1.0.0")

    def loaded(p):
        return p.ok("installiert 1.0.0") and "läuft auf diesem Rechner nicht" in p.out

    p = start("normal")
    once = list(gh.log)
    check("Zertifikat normal: jede Anfrage nur einmal", loaded(p) and len(set(once)) == len(once)
          and len(gh.connections) == len(once), p.out + "\n".join(gh.connections))
    p = start("paket", "paket")
    check("Zertifikat nur im Paket: Launcher und Spiel geladen, genau eine Verbindung mehr", loaded(p) and gh.log == once
          and gh.connections[:2] == ["github.com"] * 2 and len(gh.connections) == len(once) + 1, p.out + "\n".join(gh.connections))
    p = start("umleitung", "paket", ["release-assets.githubusercontent.com"])
    check("  ebenso, wenn jede Seite andere Zertifikate braucht", loaded(p) and gh.log == once
          and len(once) < len(gh.connections) <= 2 * len(once), p.out + "\n".join(gh.connections))
    for cert, text in (("fremd", "steckt nirgends"), ("name", "für einen anderen Namen"), ("abgelaufen", "abgelaufen")):
        p = start(cert, cert)
        check("Zertifikat %s: Meldung, kein Download, je ein zweiter Versuch" % text,
              p.error("Keine sichere Verbindung zu GitHub. Prüfe bitte: Stimmen Datum und Uhrzeit?", "")
              and not gh.log and gh.connections == ["github.com"] * 4, p.out + "\n".join(gh.log + gh.connections))
    gh.bad_tls = {}
    gh.launcher = {}
    check("  danach wieder alles gut", p.run().ok("installiert 1.0.0"), p.out)


def user_interface(gh):
    release(gh, "1.3.0")
    u = Player("ui")
    # Einstellungen eines älteren Launchers mit Serveradresse: werden nicht mehr beachtet
    with open(u.dir + "/launcher.cfg", "w") as f:
        f.write('[server]\n\naddress="203.0.113.5:7000"\nplay_only=true\ngame_port=7777\n')
    gh.log.clear()
    r = sh(GODOT, "--headless", "--path", T + "/repo/build/src", "--script", ROOT + "/tests/ui_test.gd", env=u.env(), timeout=180)
    out = r.stdout + r.stderr
    check("Regeln: erlaubte Quellen, Versionen", "REGELN geprüft" in out and "FALSCH " not in out, out)
    check("erster Start: installiert und spielbar", "START installiert=1.3.0 spielbar=true" in out, out)
    games = [x for x in out.split("\n") if x.startswith("SPIEL")]
    check("Spiel startet ohne Argumente, auch mit alter Serveradresse", games == ["SPIEL pid=true argumente=[]"], out)
    check("Launcher-Hinweis steht unter dem Ergebnis", "HINWEIS Spiel ist da. | Launcher-Update nicht möglich: kaputt" in out, out)
    check("aus dem Editor heraus kein Selbst-Update", not any("mongo-party-launcher" in x for x in gh.log), gh.log)
    check("keine Skriptfehler in der Oberfläche", "SCRIPT ERROR" not in out and "ENDE" in out, out)


def main():
    make_keys()
    gh = FakeGitHub(T + "/tls.crt", T + "/tls.key")
    static_checks()
    build(gh)
    player = online(gh)
    launcher_refused(gh)
    certificates(gh)
    user_interface(gh)
    gh.stop()
    check("offline: Meldung, installierte Version bleibt", player.run().error("Keine Verbindung zu GitHub", "1.2.0"), player.out)
    folder = sys.argv[sys.argv.index("--paket") + 1] if "--paket" in sys.argv else T + "/paket"
    package(folder)
    selbst_update.run(folder, check)
    print("--- wie Windows: Exe und Pck getrennt, laufende Exe gesperrt")
    two_files(T + "/zwei")
    selbst_update.run(T + "/zwei", check)
    print("\nERGEBNIS: %d bestanden, %d fehlgeschlagen" % (passed, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    finally:
        shutil.rmtree(T)
