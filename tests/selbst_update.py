#!/usr/bin/env python3
"""Selbst-Update des Launchers als echter Durchlauf (Linux und Windows).

    tests/selbst_update.py ORDNER

ORDNER kommt von run_tests.py --paket: zwei fertig gebaute Launcher (alt und neu), die
Releases mit Wegwerf-Schlüsseln und das Wegwerf-Zertifikat. Der alte Launcher wird in einen
Ordner mit Leerzeichen und Umlauten entpackt und aktualisiert sich gegen das nachgestellte
GitHub. Braucht nur die Python-Standardbibliothek.
"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import traceback
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fake_github import FakeGitHub  # noqa: E402

WINDOWS = os.name == "nt"
ZIP = "MongoPartyLauncher-Windows.zip" if WINDOWS else "MongoPartyLauncher-Linux.zip"
EXE = "MongoPartyLauncher.exe" if WINDOWS else "MongoPartyLauncher.x86_64"
GAME_EXE = "MongoParty.exe" if WINDOWS else "MongoParty.x86_64"


def load(folder):
    files = {}
    for name in os.listdir(folder):
        with open(os.path.join(folder, name), "rb") as f:
            files[name] = f.read()
    return files


class Install:
    """Ein Spieler mit eigenem Launcher-Ordner und eigenem Datenordner."""
    def __init__(self, base, name, package, port, exe=EXE):
        root = os.path.join(base, name)
        self.dir = os.path.join(root, "Spiele Größe ä")
        self.data = os.path.join(root, "Daten ü")
        self.user = os.path.join(self.data, "MongoPartyLauncher")
        os.makedirs(self.dir)
        os.makedirs(self.user)
        with zipfile.ZipFile(os.path.join(package, "alt-" + ZIP)) as z:
            for info in z.infolist():
                target = os.path.basename(info.filename).replace(EXE[:EXE.index(".")], exe[:exe.rindex(".")])
                with z.open(info) as src, open(os.path.join(self.dir, target), "wb") as dst:
                    shutil.copyfileobj(src, dst)
        self.exe = os.path.join(self.dir, exe)
        os.chmod(self.exe, 0o755)
        ext = os.path.splitext(exe)
        self.backup = os.path.join(self.dir, ext[0] + ".alt" + ext[1])
        self.port = port
        with open(self.user + "/launcher.cfg", "w") as f:
            f.write('[eigenes]\n\nwert="bleibt"\n')
        self.out, self.code, self.tries = "", None, []

    def command(self, *args, exe=None):
        return [exe or self.exe, "--headless", "--", *args]

    def env(self, **extra):
        return {**os.environ, "APPDATA": self.data, "LOCALAPPDATA": self.data, "XDG_DATA_HOME": self.data,
                "XDG_CONFIG_HOME": self.data, "LAUNCHER_TEST_PORT": str(self.port), **extra}

    def run(self, exe=None, **env):
        """Startet mit --auto-update. Windows zeigt Ausgaben nicht zuverlässig, dort hilft das Protokoll."""
        try:
            r = subprocess.run(self.command("--auto-update", exe=exe), env=self.env(**env), capture_output=True, timeout=180)
            self.code, self.out = r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")
        except (subprocess.TimeoutExpired, OSError) as e:
            self.code, self.out = "kein Ergebnis", repr(e)
        return self

    def version(self, versions, exe=None):
        """Welche Version ist die Startdatei wirklich? Leer = sie startet nicht."""
        self.tries = []
        for v in versions:
            try:
                code = subprocess.run(self.command("--selbsttest=" + v, exe=exe), env=self.env(), capture_output=True, timeout=60).returncode
            except (subprocess.TimeoutExpired, OSError) as e:
                code = repr(e)
            self.tries.append((v, code))
            if code == 0:
                return v
        return ""

    def game(self):
        return os.path.isfile(os.path.join(self.user, "versions", "1.0.0", GAME_EXE))

    def clean(self):
        """Nur die ausgelieferten Dateien, keine Reste im Launcher-Ordner."""
        return all(".alt" not in x and not x.startswith(".") and ".tmp" not in x for x in os.listdir(self.dir))

    def untouched(self):
        with open(self.user + "/launcher.cfg", encoding="utf-8") as f:
            return 'wert="bleibt"' in f.read()

    def age_lock(self):
        """Eine liegen gebliebene Sperre künstlich altern lassen."""
        beat = os.path.join(self.dir, ".launcher-update", "zeit")
        if os.path.exists(beat):
            os.utime(beat, (time.time() - 300,) * 2)

    def detail(self):
        logs = ""
        folder = os.path.join(self.user, "logs")
        for name in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
            try:
                with open(os.path.join(folder, name), encoding="utf-8", errors="replace") as f:
                    logs += "\n[%s]\n%s" % (name, f.read())
            except OSError as e:
                logs += "\n[%s] %r" % (name, e)
        files = [os.path.relpath(os.path.join(d, n), self.dir) for d, _, names in os.walk(self.dir) for n in names]
        return "Exit-Code %s, Selbsttests %s, Spiel da: %s\nDateien: %s\n%s%s" % (
            self.code, self.tries, self.game(), sorted(files), self.out, logs)


def wait(condition, seconds=40):
    end = time.time() + seconds
    while not condition():
        if time.time() > end:
            return False
        time.sleep(0.2)
    return True


def stop_all(name):
    """Beendet einen im Hintergrund weiterlaufenden Launcher anhand seines Dateinamens."""
    if WINDOWS:
        return subprocess.run(["taskkill", "/F", "/IM", name], capture_output=True).returncode == 0
    killed = False
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            if os.path.basename(os.readlink("/proc/%s/exe" % pid)) == name:
                os.kill(int(pid), 9)
                killed = True
        except OSError:
            pass
    return killed


def read_only(folder, on, rights="WD,AD"):
    """Sperrt den Ordner. rights (nur Windows): WD = keine neuen Dateien, AD = keine neuen Ordner."""
    if WINDOWS:
        subprocess.run(["icacls", folder, "/deny" if on else "/remove:d", "*S-1-1-0" + (":(%s)" % rights if on else "")],
                       check=True, capture_output=True)
    else:
        os.chmod(folder, 0o555 if on else 0o755)


def run(package, check):
    base = tempfile.mkdtemp(prefix="selbst-update-")
    gh = FakeGitHub(os.path.join(package, "tls.crt"), os.path.join(package, "tls.key"))
    try:
        scenarios(package, base, gh, check)
    finally:
        gh.stop()
        shutil.rmtree(base, ignore_errors=True)


def scenarios(package, base, gh, check):
    with open(os.path.join(package, "versionen.json")) as f:
        versions = old, new = json.load(f)
    launcher = load(os.path.join(package, "launcher"))
    gh.releases = {"v1.0.0": load(os.path.join(package, "spiel")), "zu-neu": load(os.path.join(package, "spiel-zu-neu"))}
    gh.latest = "v1.0.0"

    def install(name, **kw):
        gh.log.clear()
        gh.launcher = launcher
        gh.latest = "v1.0.0"
        return Install(base, name, package, gh.port, **kw)

    def loaded():
        return any("/mongo-party-launcher/" in x and x.endswith(ZIP) for x in gh.log)

    # --- Der normale Weg -----------------------------------------------------------
    p = install("normal")
    p.run()
    check("Selbst-Update %s -> %s, danach das Spiel" % (old, new),
          p.code == 0 and p.version(versions) == new and p.game(), p.detail())
    asked = [x for x in gh.log if x.startswith("github.com") and ("manifest.json" in x or x.endswith(ZIP))]
    check("  Reihenfolge: Launcher laden, neu starten, Launcher prüfen, erst dann das Spiel",
          ["/mongo-party-launcher/" in x for x in asked] == [True] * 3 + [False] * (len(asked) - 3) and len(asked) > 3 and asked[1].endswith(ZIP), gh.log)
    check("  eigene Daten unberührt", p.untouched(), p.detail())
    gh.log.clear()
    p.run()
    check("  nächster Start: nichts mehr zu tun, alles aufgeräumt",
          p.code == 0 and not loaded() and p.clean() and p.version(versions) == new, p.detail())

    ext = os.path.splitext(EXE)[1]
    p = install("umbenannt", exe="Mein Launcher ö" + ext).run()
    check("umbenannter Launcher behält seinen Namen", p.code == 0 and p.version(versions) == new
          and not os.path.exists(os.path.join(p.dir, EXE)), p.detail())

    p = install("zu-neu")
    gh.latest = "zu-neu"
    p.run()
    check("Spiel-Manifest zu neu: der neue Launcher wird trotzdem gefunden",
          p.code == 1 and p.version(versions) == new, p.detail())

    p = install("kein-update")
    gh.launcher = {}
    p.run()
    check("kein Launcher-Manifest: Launcher bleibt, Spiel geht", p.code == 0 and p.version(versions) == old and p.game() and p.clean(), p.detail())

    # Ohne --auto-update: Der alte beendet sich, der neue bleibt offen.
    p = install("offen", exe="OffenerTest" + ext)
    proc = subprocess.Popen(p.command(), env=p.env(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        proc.wait(90)
    except subprocess.TimeoutExpired:
        pass
    game = wait(p.game)
    check("normaler Start: der alte beendet sich, der neue läuft weiter und holt das Spiel",
          proc.poll() == 0 and game and stop_all(os.path.basename(p.exe)), p.detail())
    stop_all(os.path.basename(p.exe))
    time.sleep(0.5)
    check("  und es ist der neue", p.version(versions) == new, p.detail())

    # --- Fehler, jeder Schritt des Tauschs -------------------------------------------
    step = 0
    while step < 10:
        step += 1
        p = install("fehler%d" % step).run(LAUNCHER_TEST_TAUSCH="fail:%d" % step)
        if p.version(versions) == new:
            break
        check("Tausch scheitert bei Schritt %d: zurückgerollt, Spiel geht" % step,
              p.code == 0 and loaded() and p.version(versions) == old and p.clean() and p.game(), p.detail())
    check("alle Schritte des Tauschs durchprobiert", 2 < step < 10, p.detail())
    steps = step - 1

    for step in range(1, steps + 1):
        p = install("abbruch%d" % step).run(LAUNCHER_TEST_TAUSCH="kill:%d" % step)
        p.age_lock()
        state = sorted(os.listdir(p.dir))
        start = p.exe if os.path.exists(p.exe) else p.backup
        good = not p.game() and p.version(versions, start) in versions
        p.run(exe=start)
        good = good and wait(p.game) and p.version(versions) in versions and p.untouched()
        check("Abbruch vor Schritt %d: %s startet noch, Original heil" % (step, os.path.basename(start)),
              good, "%s\n%s" % (state, p.detail()))
        time.sleep(1)
        p.run()
        check("  danach aufgeräumt", p.code == 0 and p.clean(), p.detail())

    # --- Der neue läuft nicht ---------------------------------------------------------
    for kind, text in (("probelauf", "Probelauf scheitert"), ("absturz", "der neue stürzt beim Start ab"),
                       ("haengt", "der neue meldet sich nicht")):
        p = install(kind).run(LAUNCHER_TEST_VERSION=new, LAUNCHER_TEST_START=kind)
        check(text + ": der alte ist wieder da, Spiel geht",
              p.code == 0 and loaded() and p.version(versions) == old and p.clean() and p.game(), p.detail())
        gh.log.clear()
        p.run()
        check("  keine Schleife: kein neuer Versuch", p.code == 0 and not loaded() and p.version(versions) == old, p.detail())

    # --- Ordner und zweiter Launcher ----------------------------------------------------
    def refused(p):
        return p.code == 0 and "Der Ordner des Launchers ist schreibgeschützt" in p.out and not loaded() \
            and p.version(versions) == old and p.clean() and p.game()

    for rights in ["WD,AD", "WD"] if WINDOWS else ["WD,AD"]:
        p = install("gesperrt " + rights.replace(",", " "))
        read_only(p.dir, True, rights)
        p.run()
        read_only(p.dir, False)
        check("schreibgeschützter Ordner%s: nichts geladen, Spiel geht" % (" (nur Dateien)" if rights == "WD" else ""),
              refused(p), p.detail())

    # Unterordner gehen, Dateien nicht, auf jedem System: Wo die Probedatei hin soll, liegt ein Ordner.
    p = install("nur-ordner")
    blocked = os.path.splitext(p.exe)[0] + ".probe.alt.tmp"
    os.mkdir(blocked)
    p.run()
    os.rmdir(blocked)
    check("Ordner anlegen geht, Dateien nicht: nichts geladen, Spiel geht", refused(p), p.detail())

    p = install("sperre")
    os.mkdir(p.dir + "/.launcher-update")
    with open(p.dir + "/.launcher-update/zeit", "w") as f:
        f.write("1")
    p.run()
    check("anderer Launcher aktualisiert gerade: nichts geladen, Spiel geht",
          p.code == 0 and not loaded() and p.version(versions) == old and p.game(), p.detail())
    p.age_lock()
    p.run()
    check("  liegen gebliebene Sperre hält nicht ewig auf", p.code == 0 and p.version(versions) == new, p.detail())

    p = install("zwei")
    gh.launcher = {}
    p.run()     # Spiel schon da, es geht nur um den Launcher
    gh.launcher = launcher
    both = [subprocess.Popen(p.command("--auto-update"), env=p.env(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for _ in range(2)]
    codes = [x.wait(180) for x in both]
    check("zwei Launcher gleichzeitig: beide enden gut, der neue ist da",
          codes == [0, 0] and p.version(versions) == new, "%s\n%s" % (codes, p.detail()))
    p.run()
    check("  danach aufgeräumt", p.code == 0 and p.clean(), p.detail())

    if not WINDOWS:
        check("neue Startdatei ausführbar", os.stat(p.exe).st_mode & stat.S_IXUSR)


def annotate(title, text):
    """Fehler als GitHub-Annotation: Die ist öffentlich lesbar, das Protokoll nur angemeldet."""
    if os.environ.get("GITHUB_ACTIONS") == "true":
        lines = [x for x in str(text).split("\n") if x.strip() and not x.startswith("Godot Engine")]
        text = "\n".join(lines)
        if len(text) > 3500:
            text = text[:1200] + "\n[...]\n" + text[-2300:]
        for a, b in (("%", "%25"), ("\r", ""), ("\n", "%0A")):
            text, title = text.replace(a, b), title.replace(a, b)
        print("::error title=%s::%s" % (title.replace(":", "%3A").replace(",", "%2C"), text), flush=True)


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    failed = []

    def check(name, ok, detail=""):
        print("%s  %s" % ("PASS" if ok else "FAIL", name), flush=True)
        if not ok:
            failed.append(name)
            print("      " + str(detail).strip().replace("\n", "\n      "))
            # GitHub zeigt höchstens zehn Annotationen je Schritt; zwei bleiben für den Schluss frei.
            if len(failed) <= 8:
                annotate(name, detail)
    try:
        run(sys.argv[1], check)
    except Exception:
        traceback.print_exc()
        failed.append("Test abgebrochen")
        annotate("Test abgebrochen", traceback.format_exc())
    if failed:
        annotate("%d Prüfungen fehlgeschlagen" % len(failed), "\n".join(failed))
    print("\nERGEBNIS: %d fehlgeschlagen" % len(failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
