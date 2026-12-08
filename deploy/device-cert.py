#!/usr/bin/env python3
"""Minimal P-256 mTLS device CA and certificate issuer for Redlander public centers."""
import os
import subprocess
import sys
from pathlib import Path


def run(cmd):
    subprocess.run(cmd, check=True)


def init_ca(ca_dir: Path):
    ca_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(ca_dir, 0o700)
    key = ca_dir / "device-ca.key"
    cert = ca_dir / "device-ca.pem"
    if key.exists() or cert.exists():
        sys.exit(f"CA already exists in {ca_dir}")
    run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(key)])
    os.chmod(key, 0o600)
    run([
        "openssl", "req", "-new", "-x509", "-key", str(key),
        "-out", str(cert), "-days", "3650",
        "-subj", "/CN=Redlander Device CA",
        "-addext", "basicConstraints=critical,CA:TRUE,pathlen:0",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign",
    ])
    print(f"Created CA certificate: {cert}")


def issue_cert(ca_dir: Path, name: str, out_prefix: Path):
    ca_key = ca_dir / "device-ca.key"
    ca_cert = ca_dir / "device-ca.pem"
    dev_key = out_prefix.with_suffix(".key")
    dev_csr = out_prefix.with_suffix(".csr")
    dev_pem = out_prefix.with_suffix(".pem")
    dev_cer = out_prefix.with_suffix(".cer")
    ext_file = out_prefix.with_suffix(".ext")

    run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(dev_key)])
    os.chmod(dev_key, 0o600)
    run(["openssl", "req", "-new", "-key", str(dev_key), "-out", str(dev_csr), "-subj", f"/CN={name}"])
    ext_file.write_text("extendedKeyUsage=clientAuth\nkeyUsage=digitalSignature\n")
    run([
        "openssl", "x509", "-req", "-in", str(dev_csr),
        "-CA", str(ca_cert), "-CAkey", str(ca_key), "-CAcreateserial",
        "-out", str(dev_pem), "-days", "365", "-extfile", str(ext_file),
    ])
    run(["openssl", "x509", "-in", str(dev_pem), "-outform", "DER", "-out", str(dev_cer)])
    dev_csr.unlink(missing_ok=True)
    ext_file.unlink(missing_ok=True)
    serial = subprocess.check_output(
        ["openssl", "x509", "-in", str(dev_pem), "-noout", "-serial"], text=True
    ).strip().split("=")[-1]
    print(f"Issued device cert: {dev_cer}")
    print(f"Add to /etc/nginx/redlander/authorized-devices.map:\n  SUCCESS:{serial} 1;")


def main():
    if len(sys.argv) < 3:
        sys.exit("Usage:\n  device-cert.py init <ca-dir>\n  device-cert.py issue <ca-dir> <device-name> <out-prefix>")
    cmd = sys.argv[1]
    ca_dir = Path(sys.argv[2])
    if cmd == "init":
        init_ca(ca_dir)
    elif cmd == "issue" and len(sys.argv) == 5:
        issue_cert(ca_dir, sys.argv[3], Path(sys.argv[4]))
    else:
        sys.exit("Invalid arguments")


if __name__ == "__main__":
    main()
