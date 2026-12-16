#!/usr/bin/env python3
"""Publish the vendored console download artifacts (coding-agent hook packages) into the install's artifacts bucket.

  sync-console-artifacts.py <artifacts-dir> <bucket> <region> <gateway-host>

The packages are vendored from SaaS and name the SaaS detect endpoint (api.prod.straiker.ai). Every text file in each zip
is rewritten to this install's gateway host, the zip is rebuilt, and the manifest's sha256/size are recomputed, so a
customer's hooks send to their own gateway. Objects whose content already matches (sha256 object metadata) are skipped, so
re-runs only upload what changed. The manifest goes last: a download never sees a manifest that names a missing package.
"""
import hashlib, io, json, os, subprocess, sys, tempfile, zipfile

SAAS_HOSTS = ("api.prod.straiker.ai",)

def rewrite_zip(raw, host):
    out = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(raw)) as zin, zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zout:
        for info in zin.infolist():
            data = zin.read(info.filename)
            if not info.is_dir():
                try:
                    text = data.decode("utf-8")
                    for old in SAAS_HOSTS:
                        text = text.replace(old, host)
                    data = text.encode("utf-8")
                except UnicodeDecodeError:
                    pass
            zi = zipfile.ZipInfo(info.filename, info.date_time)
            zi.external_attr = info.external_attr
            zi.compress_type = zipfile.ZIP_DEFLATED
            zout.writestr(zi, data)
    return out.getvalue()

def remote_sha(bucket, region, key):
    r = subprocess.run(["aws", "s3api", "head-object", "--bucket", bucket, "--key", key, "--region", region,
                        "--query", "Metadata.sha256", "--output", "text"], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else ""

def put(bucket, region, key, data, content_type, sha):
    with tempfile.NamedTemporaryFile() as f:
        f.write(data); f.flush()
        subprocess.run(["aws", "s3api", "put-object", "--bucket", bucket, "--key", key, "--body", f.name,
                        "--content-type", content_type, "--metadata", f"sha256={sha}", "--region", region,
                        "--output", "text", "--query", "ETag"], check=True, stdout=subprocess.DEVNULL)

def main():
    root, bucket, region, host = sys.argv[1:5]
    manifest_path = os.path.join(root, "coding_agents", "v3", "manifest.json")
    manifest = json.load(open(manifest_path))
    uploaded = skipped = 0
    for agent in manifest["agents"]:
        for plat in agent["platforms"]:
            raw = open(os.path.join(root, plat["key"]), "rb").read()
            if hashlib.sha256(raw).hexdigest() != plat["sha256"]:
                sys.exit(f"vendored {plat['key']} does not match its manifest sha256")
            data = rewrite_zip(raw, host)
            sha = hashlib.sha256(data).hexdigest()
            plat["sha256"], plat["size"] = sha, len(data)
            if remote_sha(bucket, region, plat["key"]) == sha:
                skipped += 1
                continue
            put(bucket, region, plat["key"], data, "application/zip", sha)
            uploaded += 1
    body = (json.dumps(manifest, indent=2) + "\n").encode()
    msha = hashlib.sha256(body).hexdigest()
    key = "coding_agents/v3/manifest.json"
    if remote_sha(bucket, region, key) != msha:
        put(bucket, region, key, body, "application/json", msha)
        uploaded += 1
    print(f"console artifacts: {uploaded} uploaded, {skipped} unchanged (gateway host {host}, bucket {bucket})")

main()
