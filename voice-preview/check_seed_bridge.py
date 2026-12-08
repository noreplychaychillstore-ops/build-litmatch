"""Exercise the Apple client's TLS pin, preset routing and PCM validation."""

from hashlib import sha256
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import BytesIO
from pathlib import Path
import ssl
from subprocess import DEVNULL, run
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import wave


def mono_wav(rate):
    data = BytesIO()
    with wave.open(data, "wb") as output:
        output.setparams((1, 2, rate, 0, "NONE", "not compressed"))
        output.writeframes(b"\0\0" * rate)
    return data.getvalue()


def main(executable):
    source = mono_wav(48000)
    result = mono_wav(22050)
    token = "0123456789abcdef" * 2

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            payload = self.rfile.read(int(self.headers["Content-Length"]))
            if (self.headers["Authorization"] != f"Bearer {token}" or payload != source
                    or self.path != "/v1/voices/nu2"):
                self.send_error(400)
                return
            body = result if self.server.valid_pcm else result[:-2]
            self.send_response(200)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with TemporaryDirectory() as temporary:
        folder = Path(temporary)
        config, cert, key = (folder / f for f in ("openssl.cnf", "cert.pem", "key.pem"))
        config.write_text("[req]\ndistinguished_name=dn\nreq_extensions=ext\n"
                          "[dn]\n[ext]\nsubjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n", encoding="ascii")
        run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=Seed Test",
             "-config", str(config), "-extensions", "ext", "-keyout", str(key), "-out", str(cert)],
            check=True, stdout=DEVNULL, stderr=DEVNULL)
        pin = sha256(ssl.PEM_cert_to_DER_cert(cert.read_text(encoding="ascii"))).hexdigest()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        pcm = folder / "source.wav"
        pcm.write_bytes(source)
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            server.valid_pcm = True
            server.socket = context.wrap_socket(server.socket, server_side=True)
            thread = Thread(target=server.serve_forever)
            thread.start()
            try:
                prefix = f"https://127.0.0.1:{server.server_port}#"
                run([executable, f"{prefix}{pin}.{token}", str(pcm), "accept"], check=True, timeout=20)
                run([executable, f"{prefix}{'0' * 64}.{token}", str(pcm), "reject"], check=True, timeout=20)
                server.valid_pcm = False
                run([executable, f"{prefix}{pin}.{token}", str(pcm), "reject"], check=True, timeout=20)
            finally:
                server.shutdown()
                thread.join()
    print("Seed client: pinned HTTPS, preset routing, and rejection of truncated WAV verified")


if __name__ == "__main__":
    main(sys.argv[1])
