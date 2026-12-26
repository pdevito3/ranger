"""APNs for the tests: HTTP/2 over TLS, with a certificate for the names of Apple. Real curl talks to it.

It reads each answer from `answer.json` and adds each request to `requests.jsonl`, both in the given directory."""
import datetime
import json
from pathlib import Path
import socketserver
import ssl
import sys
import time

from cryptography import x509
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import Encoding, NoEncryption, PrivateFormat
from cryptography.x509.oid import NameOID
from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import DataReceived, RequestReceived, StreamEnded


def write_certificate(directory):
    key, name = ec.generate_private_key(ec.SECP256R1()), x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Fake APNs")])
    names = ["localhost", "api.sandbox.push.apple.com", "api.push.apple.com"]
    now = datetime.datetime.now(datetime.timezone.utc)
    certificate = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
                   .serial_number(1).not_valid_before(now - datetime.timedelta(days=1)).not_valid_after(now + datetime.timedelta(days=1))
                   .add_extension(x509.SubjectAlternativeName([x509.DNSName(name) for name in names]), False)
                   .add_extension(x509.BasicConstraints(ca=True, path_length=None), True).sign(key, hashes.SHA256()))
    (directory / "key.pem").write_bytes(key.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()))
    (directory / "ca.pem").write_bytes(certificate.public_bytes(Encoding.PEM))


class FakeAPNs(socketserver.ThreadingTCPServer):
    allow_reuse_address = daemon_threads = True

    def __init__(self, directory, address):
        self.directory = Path(directory)
        if not (self.directory / "ca.pem").exists():
            write_certificate(self.directory)
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(self.directory / "ca.pem", self.directory / "key.pem")
        self.context.set_alpn_protocols(["h2"])
        super().__init__(address, Handler)

    def handle_error(self, request, client_address):
        pass


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        directory = self.server.directory
        connection = H2Connection(H2Configuration(client_side=False, header_encoding="utf-8"))
        connection.initiate_connection()
        with self.server.context.wrap_socket(self.request, server_side=True) as tls:
            tls.sendall(connection.data_to_send())
            headers, body = {}, b""
            while data := tls.recv(65536):
                for event in connection.receive_data(data):
                    if isinstance(event, RequestReceived):
                        headers = dict(event.headers)
                    elif isinstance(event, DataReceived):
                        body += event.data
                        connection.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                    elif isinstance(event, StreamEnded):
                        with (directory / "requests.jsonl").open("a") as file:
                            file.write(json.dumps(dict(at=time.time(), headers=headers, body=json.loads(body))) + "\n")
                        answer = json.loads((directory / "answer.json").read_text())
                        time.sleep(answer.get("delay", 0))
                        connection.send_headers(event.stream_id, [(":status", str(answer["status"]))])
                        connection.send_data(event.stream_id, answer.get("body", "").encode(), end_stream=True)
                tls.sendall(connection.data_to_send())


if __name__ == "__main__":
    FakeAPNs(sys.argv[1], ("0.0.0.0", 443)).serve_forever()
