"""Nachgestelltes GitHub für die Tests.

Ein HTTPS-Proxy, der jede CONNECT-Anfrage selbst beantwortet: Er gibt sich mit einem
Wegwerf-Zertifikat als github.com und release-assets.githubusercontent.com aus und leitet
Release-Dateien genauso um wie das echte GitHub:

  github.com/OWNER/NAME/releases/latest/download/F -> .../releases/download/TAG/F
      -> release-assets.githubusercontent.com/... -> Datei

Das Launcher-Repo hat nur das Release mit dem festen Tag "latest" (self.launcher).
"""
import socketserver
import ssl
import threading

REPO = "/devjosh8/mongo-party/releases/"
LAUNCHER = "/devjosh8/mongo-party-launcher/releases/download/latest/"


class FakeGitHub:
    def __init__(self, cert, key):
        self.releases = {}      # tag -> {dateiname: bytes}
        self.latest = None
        self.launcher = {}      # Release des Launchers: {dateiname: bytes}
        self.mode = ""          # Störung, siehe answer()
        self.log = []           # alle Anfragen: "host pfad" bzw. "KLARTEXT ..."
        self.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.tls.load_cert_chain(cert, key)
        self.bad_tls = {}       # host -> anderer ssl.SSLContext (Zertifikatsfehler)
        self.connections = []   # host jeder Verbindung, auch der am Zertifikat gescheiterten
        outer = self

        class Handler(socketserver.BaseRequestHandler):
            def handle(self):
                outer.handle(self.request)

        class Server(socketserver.ThreadingTCPServer):
            daemon_threads = True
            allow_reuse_address = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def stop(self):
        self.server.shutdown()
        self.server.server_close()

    @staticmethod
    def _head(sock):
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = sock.recv(1 if not data else 4096) if not isinstance(sock, ssl.SSLSocket) else sock.recv(4096)
            if not chunk:
                return ""
            data += chunk
        return data.decode("latin-1")

    def handle(self, sock):
        try:
            first = self._head(sock).split("\r\n")[0].split(" ")
            if first[0] != "CONNECT":
                self.log.append("KLARTEXT " + " ".join(first))
                return
            host = first[1].rsplit(":", 1)[0]
            sock.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
            self.connections.append(host)
            with self.bad_tls.get(host, self.tls).wrap_socket(sock, server_side=True) as conn:
                while True:
                    line = self._head(conn).split("\r\n")[0].split(" ")
                    if len(line) < 2:
                        return
                    self.log.append(host + " " + line[1])
                    code, headers, body, cut = self.answer(host, line[1].split("?")[0])
                    head = "HTTP/1.1 %d X\r\nContent-Length: %d\r\n" % (code, len(body))
                    head += "".join("%s: %s\r\n" % h for h in headers.items()) + "\r\n"
                    conn.sendall(head.encode("latin-1") + (body[:len(body) // 2] if cut else body))
                    if cut:
                        return
        except (OSError, ssl.SSLError):
            pass

    def answer(self, host, path):
        """-> Status, Kopfzeilen, Inhalt, mittendrin abbrechen?"""
        def to(url):
            return 302, {"Location": url}, b"", False
        missing = (404, {}, b"Not Found", False)
        if host == "github.com" and path.startswith(LAUNCHER):
            name = path[len(LAUNCHER):]
            if self.mode == "launcher-503":
                return 503, {}, b"nope", False
            if self.mode == "launcher-fremd":
                return to("https://evil.example.org/" + name)
            if self.mode == "launcher-spiel-repo":
                return to("https://github.com%sdownload/%s/%s" % (REPO, self.latest, name))
            if name not in self.launcher:
                return missing
            return to("https://release-assets.githubusercontent.com/github-production-release-asset/launcher/%s?sp=r" % name)
        if host == "github.com" and path.lower().startswith(REPO):
            rest = path[len(REPO):].split("/")
            if rest[:2] == ["latest", "download"] and len(rest) == 3:
                if self.mode.isdigit():
                    return int(self.mode), {}, b"nope", False
                if self.mode == "http":
                    return to("http://github.com" + REPO + "download/x/" + rest[2])
                if self.mode == "fremd":
                    return to("https://evil.example.org/" + rest[2])
                if self.mode == "anderes-repo":
                    return to("https://github.com/evil/mongo-party/releases/download/v9.0.0/" + rest[2])
                if self.mode == "schleife":
                    return to("https://github.com" + path)
                if self.latest is None:
                    return missing
                return to("https://github.com%sdownload/%s/%s" % (REPO, self.latest, rest[2]))
            if rest[0] == "download" and len(rest) == 3:
                if rest[2] not in self.releases.get(rest[1], {}):
                    return missing
                if rest[2].endswith(".zip") and self.mode.startswith("paket-"):
                    if self.mode[6:].isdigit():
                        return int(self.mode[6:]), {}, b"nope", False
                    if self.mode == "paket-fremd":
                        return to("https://evil.example.org/" + rest[2])
                return to("https://release-assets.githubusercontent.com/github-production-release-asset/%s/%s?sp=r&sig=abc%%2Fd%%3D"
                          % (rest[1], rest[2]))
        if host == "release-assets.githubusercontent.com":
            tag, name = path.split("/")[-2:]
            body = (self.launcher if tag == "launcher" else self.releases.get(tag, {})).get(name)
            if body is not None:
                return 200, {"Content-Type": "application/octet-stream"}, body, \
                    self.mode == ("launcher-abbruch" if tag == "launcher" else "paket-abbruch") and name.endswith(".zip")
        return missing
