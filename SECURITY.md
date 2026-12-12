# Sicherheit

Der Launcher lädt Programme aus dem Internet (das Spiel und neuere Fassungen von sich selbst)
und startet sie. Deshalb vertraut er nicht der
Quelle, sondern nur der **Unterschrift** des Herausgebers (Josh).

## Was geprüft wird

- **Unterschrift:** Zwei öffentliche Schlüssel sind beim Bauen fest eingebaut, einer für das
  Spiel, einer für den Launcher selbst. Ein Manifest ohne gültige Signatur (RSA, SHA-256) mit dem
  jeweils passenden Schlüssel wird verworfen. Die privaten Schlüssel liegen auf Joshs Rechner und
  getrennt als Secret: der des Spiels (`RELEASE_KEY`) nur im Spiel-Repo, der des Launchers
  (`LAUNCHER_RELEASE_KEY`) nur im Launcher-Repo, jeweils nur für Releases vom Branch `main`, nie
  in einem Repo selbst. Wer nur an das Launcher-Repo kommt, kann kein Spiel-Release signieren.
- **Quelle:** Das Spiel kommt immer aus den Releases von `devjosh8/mongo-party` (`GAME_REPO` in
  `updater.gd`). Nur `https`. Jedes Ziel einer Weiterleitung wird geprüft: erlaubt sind die
  Releases dieses Repos und GitHubs Ablage `*.githubusercontent.com`. Der Launcher selbst kommt
  genauso nur aus den Releases von `devjosh8/mongo-party-launcher`.
- **Verbindung:** Zertifikat und Servername werden immer geprüft, zuerst mit den Zertifikaten des
  Systems. Nur wenn das scheitert, folgt ein einziger zweiter Versuch mit Mozillas Zertifikaten
  (`assets/ca-bundle.crt`; half er, in dieser Sitzung zuerst). Scheitert auch der, wird nichts
  geladen. Eine Wurzel, die jemand nur im eigenen System gesperrt hat, gilt mit dem Paket wieder;
  die Unterschrift schützt weiter.
- **Zweck:** Das Manifest sagt, wofür es gilt (`game`). Ein Spiel-Manifest geht nie als
  Launcher-Update durch und umgekehrt.
- **Paket:** Das Manifest nennt nur einen Dateinamen; geladen wird er aus dem Release
  `v<version>` (Launcher: `latest`). Adressen oder Pfade im Manifest werden abgelehnt. Größe und SHA-256 müssen zum
  signierten Manifest passen, mehr Bytes als angekündigt brechen den Download ab.
- **Kein Downgrade:** Installiert wird nur eine höhere Version als die vorhandene.
- **Entpacken:** Zip-Einträge mit `..` oder absoluten Pfaden werden abgelehnt, die Startdatei muss
  ein schlichter Dateiname sein. Umgeschaltet wird erst, wenn alles geprüft ist.
- **Selbst-Update:** Erst nach allen Prüfungen und einem Probelauf werden die Dateien des Launchers
  getauscht; die alte Fassung bleibt, bis die neue läuft.
- **Ausfall:** Ist GitHub nicht erreichbar, drosselt oder fehlt etwas, bleibt die installierte
  Version spielbar.

## Restrisiken

| Risiko | Folge |
|---|---|
| Joshs GitHub-Konto wird übernommen | Der Angreifer könnte ein fremdes, gültig signiertes Spiel oder einen solchen Launcher veröffentlichen. Schutz: Zwei-Faktor-Anmeldung. |
| Der private **Spiel**-Schlüssel wird gestohlen **und** jemand kann im Spiel-Repo Releases anlegen | Fremdes Spiel könnte verteilt werden. Abhilfe: neuer Schlüssel, neuer Launcher für alle. |
| Der private **Launcher**-Schlüssel wird gestohlen **und** jemand kann im Launcher-Repo Releases anlegen | Ein fremder Launcher könnte sich verteilen, und der kann am Ende auch das Spiel ersetzen. Der Spiel-Schlüssel selbst bleibt aber sicher. Abhilfe: neuer Schlüssel, neuer Launcher für alle. Schutz: Zwei-Faktor-Anmeldung, Secret nur im Environment `release`. |
| Ein privater Schlüssel geht verloren | Spiel-Schlüssel: keine Spiel-Updates mehr. Launcher-Schlüssel: keine Selbst-Updates mehr. Beides, bis alle einen neuen Launcher von Hand haben. Deshalb **beide** sichern. |
| Das GitHub-Konto, aus dem der **Launcher** kommt, wird übernommen | Neue Downloads des Launchers von Hand wären betroffen, denn die Zips prüft dabei niemand (Selbst-Updates prüft der Launcher). Schutz: Zwei-Faktor-Anmeldung. |
| Jemand mit Zugriff auf Joshs Repo stellt ein altes, echt signiertes Release wieder ein | Wer das Spiel schon hat, behält seine Version. Neue Spieler bekämen die alte. |
| Windows warnt beim ersten Start (SmartScreen) | Der Launcher hat kein gekauftes Zertifikat. |
