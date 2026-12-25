"""Remove compromised emSign roots from the CA bundle.

The Muse Gadget SDK refuses to connect while the system trust store
trusts emSign ECC Root CA - G3 (eMudhra intermediate keys compromised).
"""
import sys

from cryptography import x509

path = sys.argv[1] if len(sys.argv) > 1 else "/etc/ssl/certs/ca-certificates.crt"
data = open(path, "rb").read().split(b"-----BEGIN CERTIFICATE-----")
out, removed = [], 0
for chunk in data:
    if b"-----END CERTIFICATE-----" not in chunk:
        if chunk.strip():
            out.append(chunk)
        continue
    pem = b"-----BEGIN CERTIFICATE-----" + chunk
    try:
        subj = x509.load_pem_x509_certificate(pem).subject.rfc4514_string()
    except Exception:
        subj = ""
    if "emSign" in subj:
        removed += 1
        continue
    out.append(pem)
open(path, "wb").write(b"".join(out))
print(f"strip-emsign: removed {removed} from {path}")
