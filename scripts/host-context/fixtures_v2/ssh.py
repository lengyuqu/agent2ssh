"""Authentication oracle. The SSH server only returns a fixed synthetic marker."""
from base64 import b64encode
from hmac import compare_digest
from io import BytesIO
import logging
from select import select
import socket
from socketserver import BaseRequestHandler, ThreadingTCPServer
from threading import Event


class Endpoint(ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, passwords):
        import paramiko

        logging.getLogger("paramiko.transport").setLevel(logging.CRITICAL)
        self.paramiko = paramiko
        self.passwords = passwords
        self.keys = {}
        self.events = []
        self.host_key = paramiko.RSAKey.generate(2048)
        super().__init__(("127.0.0.1", 0), SshHandler)

    @property
    def port(self):
        return self.server_address[1]


class SshHandler(BaseRequestHandler):
    def handle(self):
        endpoint = self.server
        ssh = endpoint.paramiko
        completed = Event()

        class Access(ssh.ServerInterface):
            def get_allowed_auths(self, _username):
                return "password,publickey"

            def check_auth_password(self, username, password):
                expected = endpoint.passwords.get(username)
                allowed = expected is not None and compare_digest(expected, password)
                endpoint.events.append((username, "password", allowed))
                return ssh.AUTH_SUCCESSFUL if allowed else ssh.AUTH_FAILED

            def check_auth_publickey(self, username, key):
                allowed = endpoint.keys.get(username) == key.asbytes()
                endpoint.events.append((username, "publickey", allowed))
                return ssh.AUTH_SUCCESSFUL if allowed else ssh.AUTH_FAILED

            def check_channel_request(self, kind, _chanid):
                return ssh.OPEN_SUCCEEDED if kind == "session" else ssh.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

            def check_channel_exec_request(self, _channel, command):
                if command != b"printf wdv18-auth":
                    return False
                completed.set()
                return True

        transport = ssh.Transport(self.request)
        try:
            transport.add_server_key(endpoint.host_key)
            transport.start_server(server=Access())
            channel = transport.accept(6)
            if channel is not None and completed.wait(5):
                channel.sendall(b"wdv18-auth")
                channel.send_exit_status(0)
                channel.shutdown_write()
        except (OSError, EOFError, ssh.SSHException):
            pass
        finally:
            transport.close()


class Proxy(ThreadingTCPServer):
    """Forward only to the fixture SSH socket with the fixture proxy credential."""
    daemon_threads = True

    def __init__(self, endpoint, username, password):
        super().__init__(("127.0.0.1", 0), ConnectHandler)
        self.endpoint = endpoint
        self.authority = f"127.0.0.1:{endpoint.port}".encode()
        self.auth = b"Basic " + b64encode(f"{username}:{password}".encode())
        self.accepted = []

    @property
    def port(self):
        return self.server_address[1]


class ConnectHandler(BaseRequestHandler):
    def handle(self):
        conn = self.request
        conn.settimeout(8)
        try:
            headers = BytesIO()
            while not headers.getvalue().endswith(b"\r\n\r\n") and headers.tell() < 8192:
                byte = conn.recv(1)
                if not byte:
                    return
                headers.write(byte)
            request, *fields = headers.getvalue().split(b"\r\n")
            auth = next((f.split(b":", 1)[1].strip() for f in fields
                         if f.lower().startswith(b"proxy-authorization:")), b"")
            allowed = request == b"CONNECT " + self.server.authority + b" HTTP/1.1" and compare_digest(auth, self.server.auth)
            self.server.accepted.append(allowed)
            if not allowed:
                conn.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")
                return
            with socket.create_connection(self.server.endpoint.server_address, timeout=5) as upstream:
                conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                peers = {conn: upstream, upstream: conn}
                while True:
                    readable, _, _ = select(list(peers), [], [], 8)
                    if not readable:
                        break
                    for source in readable:
                        chunk = source.recv(65536)
                        if not chunk:
                            return
                        peers[source].sendall(chunk)
        except OSError:
            pass
