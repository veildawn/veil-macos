"""Keep Debug builds on a stable Apple Development identity without requiring one in CI."""
import hashlib
import json
import os
from pathlib import Path
import re
import ssl
import subprocess


def development_identity(team):
    # Only consider usable identities. Certificate display names contain a
    # developer identifier, which is not necessarily the Team ID.
    identities = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    usable = re.findall(r'([A-F0-9]{40}) "Apple Development:', identities)
    if not usable:
        return None
    certificates = subprocess.check_output(["security", "find-certificate", "-a", "-c", "Apple Development:", "-p"], text=True)
    matches = {}
    for pem in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", certificates, re.S):
        fingerprint = hashlib.sha1(ssl.PEM_cert_to_DER_cert(pem)).hexdigest().upper()
        if fingerprint not in usable:
            continue
        subject = subprocess.check_output(["openssl", "x509", "-noout", "-subject", "-nameopt", "RFC2253"], input=pem, text=True)
        match = re.search(r"(?:^|,)OU=([A-Z0-9]{10})(?:,|$)", subject)
        if match and (not team or match[1] == team):
            matches[fingerprint] = match[1]
    if len(set(matches.values())) == 1:
        identity = next(key for key in usable if key in matches)
        return {"CODE_SIGN_IDENTITY": identity, "DEVELOPMENT_TEAM": matches[identity]}
    return None


def main():
    team = os.environ.get("VEIL_TEAM_ID")
    # Prefer the team of the installed release when several teams are available.
    installed = Path("/Applications/Veil.app")
    if not team and installed.exists():
        info = subprocess.run(["codesign", "-dv", str(installed)], capture_output=True, text=True)
        match = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", info.stderr, re.M)
        if match:
            team = match[1]
    settings = development_identity(team)
    if not settings and os.environ.get("VEIL_TEAM_ID"):
        raise SystemExit("No valid Apple Development identity matches VEIL_TEAM_ID.")
    if not settings:
        print("warning: Using ad-hoc Debug signing. macOS may request permissions again after each rebuild.")
    else:
        print("Debug signing with Apple Development team", settings["DEVELOPMENT_TEAM"])
    path = Path(".build/debug-signing.yml")
    path.parent.mkdir(exist_ok=True)
    path.write_text(json.dumps({"settings": {"configs": {"Debug": settings or {}}}}) + "\n")


if __name__ == "__main__":
    main()
