"""Exercise HTTPS and TLS termination against an isolated real Unix daemon."""

from hashlib import sha256
from http.client import HTTPConnection, HTTPSConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from daemon_ready import is_listening

EXE = Path(sys.argv.pop(1)).resolve()
AUTHORITY = "test-authority"
RPC = "/rpc/" + AUTHORITY
ADMIN = "test-administrator-token-0000000000000000"
SCOPED = "test-worker-token-0000000000000000"
DEADLINE = 15


def request(method, **params):
    return dict(jsonrpc="2.0", workgraph_api="0.7", id=method, method=method, params=params)


class TlsProxy(ThreadingHTTPServer):
    """Forward ordinary requests, with one deliberate lost reply after commitment."""

    def __init__(self, upstream_port, certificate, key):
        super().__init__(("127.0.0.1", 0), ForwardRpc)
        self.upstream_port = upstream_port
        self.dropped = None
        self.reply_dropped = threading.Event()
        self.close_next_reply = threading.Event()
        self.requests_lock = threading.Lock()
        self.requests = []
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(certificate, key)
        self.socket = context.wrap_socket(self.socket, server_side=True)

    def request_log(self):
        with self.requests_lock:
            return list(self.requests)


class ForwardRpc(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        envelope = json.loads(body)
        with self.server.requests_lock:
            self.server.requests.append((self.client_address, envelope["method"]))
        upstream = HTTPConnection("127.0.0.1", self.server.upstream_port, timeout=DEADLINE)
        try:
            upstream.request("POST", self.path, body, {
                field: self.headers[field] for field in ("Authorization", "Content-Type")
            })
            response = upstream.getresponse()
            payload = response.read()
            self.send_response(response.status)
            if response.getheader("Content-Type"):
                self.send_header("Content-Type", response.getheader("Content-Type"))
            self.send_header("Transfer-Encoding", "chunked")
            if self.server.close_next_reply.is_set():
                self.server.close_next_reply.clear()
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()
            if payload:
                self.wfile.write(f"{len(payload):x}\r\n".encode() + payload + b"\r\n")
            if (envelope["params"].get("mutation_id") == "lost-reply"
                    and not self.server.reply_dropped.is_set()):
                # A complete JSON value without the final HTTP chunk is not a receipt.
                self.server.dropped = (response.status, json.loads(payload))
                self.server.reply_dropped.set()
                self.close_connection = True
                return
            self.wfile.write(b"0\r\n\r\n")
        finally:
            upstream.close()

    def log_message(self, _format, *args):
        pass


class HttpTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="wg-http-", dir="/tmp")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.address = self.root / "socket"
        daemon, log = self.start("daemon", "serve", self.root / "registry", self.address)
        self.wait_ready(daemon, log, lambda: is_listening(self.address))
        for workspace in ("mine", "other"):
            self.local("workspace.create", workspace_id=workspace, actor_id="operator",
                       mutation_id="create-" + workspace, root=str(self.root / workspace),
                       name=workspace)
        self.profile = self.write_private("profile.json", json.dumps(dict(
            socket=str(self.address), authority=AUTHORITY,
            workspace_id="mine", actor_id="worker", admin=False,
            methods=["initialize", "workspace.get", "workspace.receipt", "ticket.create",
                     "ticket.list", "transaction.apply", "transaction.preflight", "inbox.ack",
                     "upload.begin", "upload.chunk", "resource.finish_upload",
                     "resource.read_chunk"],
        )))
        self.tokens = {token: self.write_private(name, token + "\n")
                       for token, name in [(ADMIN, "admin.token"), (SCOPED, "worker.token")]}
        self.certificate = self.root / "localhost.pem"
        self.key = self.root / "localhost.key"
        config = self.root / "openssl.cnf"
        config.write_text("""[req]
distinguished_name = dn
x509_extensions = extensions
prompt = no
[dn]
CN = localhost
[extensions]
subjectAltName = DNS:localhost
basicConstraints = critical,CA:TRUE
keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign
extendedKeyUsage = serverAuth
""")
        result = subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-config", config, "-keyout", self.key, "-out", self.certificate],
            capture_output=True, timeout=DEADLINE,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.tls = ssl.create_default_context(cafile=self.certificate)

    def write_private(self, name, content):
        path = self.root / name
        path.touch(mode=0o600, exist_ok=False)
        path.write_text(content)
        return path

    def start(self, name, *args):
        log = self.root / (name + ".log")
        with log.open("wb") as output:
            process = subprocess.Popen([EXE, *args], stdout=output, stderr=output)

        def stop():
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=DEADLINE)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=DEADLINE)

        self.addCleanup(stop)
        return process, log

    def wait_ready(self, process, log, probe):
        deadline = time.monotonic() + DEADLINE
        while process.poll() is None and time.monotonic() < deadline:
            try:
                if probe():
                    return
            except ConnectionRefusedError:
                pass
            time.sleep(.01)
        self.fail(f"service exited or never became ready: {log.read_text()}")

    def start_http(self, transport):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        config = dict(socket=str(self.address), authority=AUTHORITY, bind="127.0.0.1",
                      port=port, transport=transport, credentials=[
                          dict(role="admin", token_sha256=sha256(ADMIN.encode()).hexdigest()),
                          dict(role="scoped", token_sha256=sha256(SCOPED.encode()).hexdigest(),
                               profile=str(self.profile)),
                      ])
        if transport == "tls":
            config.update(certificate_file=str(self.certificate), private_key_file=str(self.key))
        path = self.write_private(transport + ".json", json.dumps(config))
        service, log = self.start(transport, "serve-http", path)

        def healthy():
            connection = (self.https(port) if transport == "tls" else
                          HTTPConnection("127.0.0.1", port, timeout=1))
            try:
                connection.request("GET", "/healthz")
                response = connection.getresponse()
                response.read()
                self.assertEqual(response.status, 200, log.read_text())
                return True
            finally:
                connection.close()

        self.wait_ready(service, log, healthy)
        return port

    def https(self, port):
        return HTTPSConnection("localhost", port, context=self.tls, timeout=DEADLINE)

    def run_cli(self, args, *, env=None, expected=0):
        command = subprocess.run([EXE, *args], env=env, capture_output=True, timeout=DEADLINE)
        self.assertEqual(command.returncode, expected, command)
        return json.loads(command.stdout)

    def local(self, method, **params):
        return self.run_cli(["call", self.address, method, json.dumps(params)])["result"]

    def online(self, port, token, *args, host="localhost", expected=0):
        url = f"https://{host}:{port}{RPC}"
        env = dict(os.environ, WORKGRAPH_TOKEN_FILE=str(self.tokens[token]),
                   SSL_CERT_FILE=str(self.certificate))
        return self.run_cli(["--url", url, *args], env=env, expected=expected)

    def post(self, connection, token, value, *, path=RPC, status=200):
        headers = {"Content-Type": "application/json"}
        if token is not None:
            headers["Authorization"] = "Bearer " + token
        connection.request("POST", path, json.dumps(value).encode(), headers)
        response = connection.getresponse()
        body = response.read()
        self.assertEqual(response.status, status, body)
        if status == 200:
            self.assertEqual(response.getheader("Content-Type", "").split(";", 1)[0],
                             "application/json")
            reply = json.loads(body)
            self.assertEqual(reply["id"], value["id"], reply)
            return reply

    def test_direct_tls_authorization_and_keepalive(self):
        port = self.start_http("tls")
        connection = self.https(port)
        self.addCleanup(connection.close)
        for invalid in (None, "unknown-token-0000000000000000000000"):
            with self.subTest(token=invalid):
                self.post(connection, invalid, request("initialize"), status=401)
        self.post(connection, ADMIN, request("initialize"), path="/rpc/elsewhere", status=404)
        connection.request("GET", RPC, headers={"Authorization": "Bearer " + ADMIN})
        response = connection.getresponse()
        response.read()
        self.assertEqual(response.status, 405)
        for length, status in ((None, 411), (2**31, 413)):
            with self.subTest(content_length=length):
                connection.putrequest("POST", RPC)
                connection.putheader("Authorization", "Bearer " + ADMIN)
                if length is not None:
                    connection.putheader("Content-Length", str(length))
                connection.endheaders()
                response = connection.getresponse()
                response.read()
                self.assertEqual(response.status, status)
        for content_type in (None, "text/plain", "application/x-www-form-urlencoded"):
            with self.subTest(content_type=content_type):
                headers = {"Authorization": "Bearer " + ADMIN}
                if content_type:
                    headers["Content-Type"] = content_type
                connection.request("POST", RPC, json.dumps(request("initialize")), headers)
                response = connection.getresponse()
                response.read()
                self.assertEqual(response.status, 415)
        self.assertIn("result", self.post(connection, SCOPED, request("initialize")))
        first_socket = connection.sock
        self.assertIsNotNone(first_socket)
        visible = self.post(connection, SCOPED,
                            dict(request("workspace.get", workspace_id="mine"), id=42))
        self.assertIn("result", visible)
        self.assertIs(connection.sock, first_socket)

        def blocked(method, **params):
            reply = self.post(connection, SCOPED, request(method, **params))
            self.assertEqual(reply["error"]["data"]["kind"], "Blocked", reply)

        blocked("workspace.get", workspace_id="other")
        blocked("workspace.list")
        blocked("ticket.create", workspace_id="mine", actor_id="spoofed",
                mutation_id="spoof", title="Rejected")
        permitted = dict(method="ticket.create", params=dict(ticket_id="allowed", title="Allowed"))
        denied = dict(method="comment.add", params=dict(
            target=dict(kind="ticket", id="allowed"), body="A disallowed child",
        ))
        wrong_recipient = dict(method="inbox.ack", params=dict(
            consumer_id="client", notification_ids=["1"], recipient=dict(kind="actor", id="other"),
        ))
        for method in ("transaction.preflight", "transaction.apply"):
            identity = dict(workspace_id="mine", actor_id="worker")
            if method == "transaction.apply":
                identity["mutation_id"] = "transaction"
            for child in (denied, wrong_recipient):
                blocked(method, operations=[permitted, child], **identity)
            self.assertEqual(self.local("ticket.list", workspace_id="mine")["data"]["items"], [])
            result = self.post(connection, SCOPED, request(method, operations=[permitted], **identity))
            self.assertIn("result", result)
        tickets = self.local("ticket.list", workspace_id="mine")["data"]["items"]
        self.assertEqual([ticket["ticket_id"] for ticket in tickets], ["allowed"])
        workspaces = self.post(connection, ADMIN, request("workspace.list"))["result"]["data"]["workspaces"]
        self.assertEqual({workspace["workspace_id"] for workspace in workspaces}, {"mine", "other"})
        self.assertIs(connection.sock, first_socket)

        rejected = self.online(port, SCOPED, "ticket", "create", "--workspace-id", "mine",
                               "--actor-id", "worker", "--mutation-id", "wrong-host", "--title",
                               "Wrong server name", host="127.0.0.1", expected=1)
        self.assertEqual(rejected["error"]["data"]["kind"], "Storage_unavailable", rejected)
        receipt = self.local("workspace.receipt", workspace_id="mine", actor_id="worker",
                             mutation_id="wrong-host")["data"]
        self.assertEqual(receipt["status"], "absent")

    def test_credential_configuration_fails_closed(self):
        digest = sha256(ADMIN.encode()).hexdigest()
        admin = {"role": "admin", "token_sha256": digest}
        gateway = dict(bind="127.0.0.1", port=8443, authority=AUTHORITY,
                       socket=str(self.address), transport="proxy-http", credentials=[admin])
        config = self.write_private("invalid.json", "")
        for changes in ({"credentials": []}, {"credentials": [admin, admin]},
                        {"credentials": [dict(admin, role="owner")]},
                        {"credentials": [dict(admin, profile=str(self.profile))]},
                        {"transport": "tls"}, {"transport": "proxy-http", "private_key_file": str(self.key)},
                        {"authority": "elsewhere", "credentials": [
                            dict(admin, role="scoped", profile=str(self.profile))]}):
            with self.subTest(changes=changes):
                config.write_text(json.dumps({**gateway, **changes}))
                result = subprocess.run([EXE, "serve-http", config], capture_output=True, timeout=DEADLINE)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn(ADMIN.encode(), result.stderr)

    def test_proxy_identity_headers_do_not_grant_access(self):
        connection = HTTPConnection("127.0.0.1", self.start_http("proxy-http"), timeout=DEADLINE)
        self.addCleanup(connection.close)
        headers = {"X-Forwarded-User": "admin", "X-Forwarded-Proto": "https",
                   "X-Forwarded-For": "127.0.0.1", "Content-Type": "application/json"}
        connection.request("POST", RPC, json.dumps(request("workspace.list")), headers)
        reply = connection.getresponse()
        reply.read()
        self.assertEqual(reply.status, 401)
        headers["Authorization"] = "Bearer " + SCOPED
        connection.request("POST", RPC, json.dumps(request("workspace.list")), headers)
        reply = connection.getresponse()
        self.assertEqual(reply.status, 200)
        self.assertEqual(json.load(reply)["error"]["data"]["kind"], "Blocked")

    def test_tls_wait_disconnect_and_ordered_reuse(self):
        port = self.start_http("tls")

        def wait_observers(count):
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                if int(self.local("daemon.load")["data"]["parked_observers"]) == count:
                    return
                time.sleep(.01)
            self.fail(f"daemon did not reach {count} parked observers")

        def wait_request():
            revision = self.local("workspace.get", workspace_id="mine")["meta"]["workspace_revision"]
            return json.dumps(request(
                "changes.wait", workspace_id="mine", after=revision, timeout_ms="25000",
            )).encode()

        def wake_wait(mutation):
            self.local("ticket.create", workspace_id="mine", actor_id="operator",
                       mutation_id=mutation, title=mutation)

        def send_request(tls, body, follow=b""):
            head = (f"POST {RPC} HTTP/1.1\r\nHost: localhost\r\n"
                    f"Authorization: Bearer {ADMIN}\r\nContent-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n")
            tls.sendall(head.encode() + body + follow)

        with socket.create_connection(("localhost", port), timeout=DEADLINE) as raw:
            with self.tls.wrap_socket(raw, server_hostname="localhost") as tls:
                send_request(tls, wait_request())
                wait_observers(1)
                # Graceful TLS shutdown with an RPC still parked upstream.
                tls.settimeout(5)
                with tls.unwrap():
                    wait_observers(0)

        connection = self.https(port)
        self.addCleanup(connection.close)
        connection.request("POST", RPC, wait_request(), {"Authorization": "Bearer " + ADMIN,
                                                          "Content-Type": "application/json"})
        original_socket = connection.sock
        wait_observers(1)
        wake_wait("wake-keepalive")
        response = connection.getresponse()
        self.assertEqual(response.status, 200)
        self.assertTrue(json.loads(response.read())["result"]["data"]["items"])
        self.assertIn("result", self.post(connection, ADMIN, request("initialize")))
        self.assertIs(connection.sock, original_socket)

        with socket.create_connection(("localhost", port), timeout=DEADLINE) as raw:
            with self.tls.wrap_socket(raw, server_hostname="localhost") as tls:
                health = b"GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                send_request(tls, wait_request(), follow=health)
                wait_observers(1)
                wake_wait("wake-pipeline")
                with tls.makefile("rb") as stream:
                    for expected_id in ("changes.wait", None):
                        self.assertEqual(stream.readline(), b"HTTP/1.1 200 OK\r\n")
                        headers = {}
                        for line in iter(stream.readline, b"\r\n"):
                            self.assertTrue(line, "EOF in HTTP response headers")
                            key, value = line.split(b":", 1)
                            headers[key.lower()] = value.strip()
                        payload = json.loads(stream.read(int(headers[b"content-length"])))
                        self.assertEqual(payload.get("id"), expected_id)
                        if expected_id is not None:
                            self.assertTrue(payload["result"]["data"]["items"])
                        else:
                            self.assertEqual(payload, {})

    def test_cli_admin_and_multichunk_transfer(self):
        port = self.start_http("tls")
        identity = ["--workspace-id", "new-workspace", "--actor-id", "operator"]
        self.online(port, ADMIN, "workspace", "create", *identity, "--mutation-id", "create",
                    "--root", self.root / "new-workspace", "--name", "Remote Workspace")
        self.online(port, ADMIN, "workspace", "update", *identity, "--mutation-id", "rename",
                    "--expected-revision", "0", "--name", "Renamed Workspace")
        self.online(port, ADMIN, "workspace", "archive", *identity, "--mutation-id", "archive",
                    "--expected-revision", "1", "--archived", "true")
        listing = self.online(port, ADMIN, "workspace", "list")["result"]["data"]
        entry = next(workspace for workspace in listing["workspaces"]
                     if workspace["workspace_id"] == "new-workspace")
        self.assertEqual(entry["name"], "Renamed Workspace")
        self.assertTrue(entry["archived"])

        proxy = self.start_proxy()
        source = self.root / "upload.bin"
        destination = self.root / "download.bin"
        payload = bytes(range(256)) * 8193
        source.write_bytes(payload)
        uploaded = self.online(proxy.server_port, SCOPED, "resource", "upload", "--workspace-id", "mine",
                               "--actor-id", "worker", "--resource-id", "attachment",
                               "--expected-revision", "0", "--title", "Attachment",
                               "--file", source, "--mutation-id", "upload")["result"]
        self.assertTrue(uploaded["meta"]["durable"])
        uploads = proxy.request_log()
        methods = [method for _, method in uploads]
        self.assertIn("upload.begin", methods)
        self.assertGreater(methods.count("upload.chunk"), 1)
        self.assertIn("resource.finish_upload", methods)
        self.assertEqual(len({peer for peer, _ in uploads}), 1)

        def download(destination, expected_connections):
            start = len(proxy.request_log())
            self.online(proxy.server_port, SCOPED, "resource", "download", "--workspace-id", "mine",
                        "--resource-id", "attachment", "--destination", destination)
            self.assertEqual(destination.read_bytes(), payload)
            downloads = proxy.request_log()[start:]
            self.assertGreater([method for _, method in downloads].count("resource.read_chunk"), 1)
            self.assertEqual(len({peer for peer, _ in downloads}), expected_connections)

        download(destination, expected_connections=1)
        proxy.close_next_reply.set()
        download(self.root / "download-after-close.bin", expected_connections=2)

    def start_proxy(self):
        upstream_port = self.start_http("proxy-http")
        proxy = TlsProxy(upstream_port, self.certificate, self.key)
        self.addCleanup(proxy.server_close)
        thread = threading.Thread(target=proxy.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join, DEADLINE)
        self.addCleanup(proxy.shutdown)
        return proxy

    def test_reverse_proxy_lost_reply_and_exact_retry(self):
        proxy = self.start_proxy()
        port = proxy.server_port

        context = self.write_private("context.json", json.dumps(dict(
            url=f"https://localhost:{port}{RPC}", token_file=str(self.tokens[SCOPED]),
            workspace_id="mine", actor_id="worker",
        )))
        env = dict(os.environ, SSL_CERT_FILE=str(self.certificate))
        env.pop("WORKGRAPH_TOKEN_FILE", None)
        saved = self.root / "lost-request.json"
        identity = ["--context", context]
        lost = self.run_cli([*identity, "ticket", "create", "--ticket-id", "one",
                             "--mutation-id", "lost-reply", "--title", "Committed once",
                             "--save-request", saved], env=env, expected=1)
        self.assertEqual(lost["error"]["data"]["kind"], "Outcome_unknown", lost)
        self.assertTrue(proxy.reply_dropped.wait(DEADLINE))
        status, dropped = proxy.dropped
        self.assertEqual(status, 200)
        self.assertTrue(dropped["result"]["meta"]["durable"])

        receipt = self.local("workspace.receipt", workspace_id="mine", actor_id="worker",
                             mutation_id="lost-reply")["data"]
        self.assertEqual(receipt["status"], "committed")
        recovered = self.run_cli([*identity, "retry", saved], env=env)
        self.assertEqual(dropped["result"], receipt["response"])
        self.assertEqual(recovered["result"], dropped["result"])
        tickets = self.run_cli([*identity, "ticket", "list"], env=env)["result"]["data"]["items"]
        self.assertEqual([ticket["ticket_id"] for ticket in tickets], ["one"])


if __name__ == "__main__":
    unittest.main()
