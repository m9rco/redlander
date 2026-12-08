#!/usr/bin/env python3
"""Issue per-device P-256 mTLS certificates and nginx allowlist entries using OpenSSL 3+."""
import argparse
import os
import re
import secrets
import shutil
import subprocess
import tempfile
from pathlib import Path


def openssl(*args):
    return subprocess.run(["openssl", *args], check=True, stdout=subprocess.PIPE).stdout


def init_ca(directory: Path):
    directory.mkdir(parents=True, mode=0o700, exist_ok=False)
    try:
        openssl(
            "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
            "-nodes", "-sha256", "-days", "3650",
            "-subj", "/CN=Redlander Device CA",
            "-addext", "basicConstraints=critical,CA:TRUE,pathlen:0",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign",
            "-keyout", str(directory / "device-ca.key"),
            "-out", str(directory / "device-ca.pem"),
        )
        os.chmod(directory / "device-ca.key", 0o600)
        print(f"Initialized Redlander Device CA in {directory}")
    except BaseException:
        shutil.rmtree(directory, ignore_errors=True)
        raise


def valid_label(value: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", value):
        raise argparse.ArgumentTypeError("use 1 to 64 letters, digits, underscores or hyphens")
    return value


def issue(ca_dir: Path, label: str, public_key: Path, output: Path):
    """Sign a device-generated P-256 public key (SPKI PEM); private key stays on device."""
    openssl("pkey", "-pubin", "-in", str(public_key), "-pubcheck", "-noout")
    serial = format((1 << 126) | secrets.randbits(126), "X")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp_str:
        tmp = Path(tmp_str)
        ext = tmp / "ext.cnf"
        ext.write_text(
            "basicConstraints=critical,CA:FALSE\n"
            "keyUsage=critical,digitalSignature\n"
            "extendedKeyUsage=clientAuth\n"
            "authorityKeyIdentifier=keyid:always\n"
        )
        cert_pem = tmp / "cert.pem"
        openssl(
            "x509", "-new", "-force_pubkey", str(public_key),
            "-subj", f"/CN={label}",
            "-CA", str(ca_dir / "device-ca.pem"),
            "-CAkey", str(ca_dir / "device-ca.key"),
            "-set_serial", f"0x{serial}",
            "-days", "365", "-sha256",
            "-extfile", str(ext),
            "-out", str(cert_pem),
        )
        openssl("verify", "-purpose", "sslclient", "-CAfile", str(ca_dir / "device-ca.pem"), str(cert_pem))
        cert_der = tmp / "cert.der"
        openssl("x509", "-in", str(cert_pem), "-outform", "DER", "-out", str(cert_der))
        if output.exists():
            output.unlink()
        os.link(cert_der, output)
    print(f"Issued device certificate: {output} (serial={serial})")


def cert_serial(cert_der: Path) -> str:
    line = openssl("x509", "-inform", "DER", "-in", str(cert_der), "-noout", "-serial").decode().strip()
    serial = line.split("=", 1)[1].upper()
    if not re.fullmatch(r"[0-9A-F]+", serial):
        raise ValueError("invalid certificate serial")
    return serial


def grant(cert_der: Path):
    serial = cert_serial(cert_der)
    # Quoted case-sensitive regex because nginx plain map entries are case-insensitive.
    print(f'"~^SUCCESS:{serial}$" 1;')


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)

    p_init = sub.add_parser("init")
    p_init.add_argument("ca_dir", type=Path)

    p_issue = sub.add_parser("issue")
    p_issue.add_argument("ca_dir", type=Path)
    p_issue.add_argument("label", type=valid_label)
    p_issue.add_argument("public_key", type=Path)
    p_issue.add_argument("output", type=Path)

    p_grant = sub.add_parser("grant")
    p_grant.add_argument("cert", type=Path)

    p_serial = sub.add_parser("serial")
    p_serial.add_argument("cert", type=Path)

    args = parser.parse_args()
    if args.action == "init":
        init_ca(args.ca_dir)
    elif args.action == "issue":
        issue(args.ca_dir, args.label, args.public_key, args.output)
    elif args.action == "grant":
        grant(args.cert)
    elif args.action == "serial":
        print(cert_serial(args.cert))


if __name__ == "__main__":
    main()
