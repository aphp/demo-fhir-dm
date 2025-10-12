#!/usr/bin/env python3
import os, sys, json, glob
from urllib.parse import urljoin
import requests
from dotenv import load_dotenv

load_dotenv()

BUNDLES_DIR = os.getenv("BUNDLES_DIR", "_bundles_json")
BASE = os.getenv("HAPI_BASE_URL", "http://health_data_platform_hapi:8080")
TLS_VERIFY = os.getenv("HAPI_TLS_VERIFY", "true").lower() not in ("0","false","no","off")

def pick_base(base: str) -> str:
    """
    Try `<base>/metadata` then `<base>/fhir/metadata` and return the working root.
    """
    candidates = [
        (base.rstrip("/") + "/"),                      # e.g. http://...:8080/
        (base.rstrip("/") + "/fhir/"),                 # e.g. http://...:8080/fhir/
    ]
    sess = requests.Session()
    for root in candidates:
        try:
            r = sess.get(urljoin(root, "metadata"), headers={"Accept":"application/fhir+json"}, verify=TLS_VERIFY, timeout=15)
            if r.status_code == 200:
                return root
        except Exception:
            pass
    raise SystemExit(f"Could not reach HAPI metadata at any of: {', '.join(urljoin(r,'metadata') for r in candidates)}")

def post_bundle(root: str, path: str) -> bool:
    """
    POST a transaction bundle. Returns True on 2xx.
    """
    with open(path, "rb") as fh:
        data = fh.read()
    urls_to_try = [
        urljoin(root, "?_format=json&_pretty=true"),
        urljoin(root, "/?_format=json&_pretty=true"),
    ]
    headers_list = [
        {"Content-Type":"application/fhir+json", "Accept":"application/fhir+json"},
        {"Content-Type":"application/json+fhir", "Accept":"application/json+fhir"},
    ]

    # Save the request body for debugging
    dbg_req = path.replace(".json", ".request.json")
    try:
        with open(dbg_req, "wb") as out:
            out.write(data)
    except Exception:
        pass

    last_err = None
    for url in urls_to_try:
        for headers in headers_list:
            try:
                resp = requests.post(url, data=data, headers=headers, verify=TLS_VERIFY, timeout=60)
                if 200 <= resp.status_code < 300:
                    return True
                last_err = f"[{url} | {headers.get('Content-Type')}] HTTP {resp.status_code}, Resp-CT: {resp.headers.get('Content-Type')}"
            except Exception as e:
                last_err = f"{url} -> {e}"
    if last_err:
        print(f"   Upload failed with diagnostics:\n{last_err}\n")
    return False

def main():
    if not os.path.isdir(BUNDLES_DIR):
        sys.exit(f"Bundles dir not found: {BUNDLES_DIR}")

    root = pick_base(BASE)
    print(f"Using HAPI base: {root}")

    files = sorted(glob.glob(os.path.join(BUNDLES_DIR, "*.json")))
    if not files:
        print("No bundle files to upload.")
        return

    ok = 0
    for i, fpath in enumerate(files, 1):
        print(f"→ Upload {os.path.basename(fpath)} ({i}/{len(files)})")
        if post_bundle(root, fpath):
            ok += 1
        else:
            print(f"   Saved request to: {fpath.replace('.json', '.request.json')}")
    print(f"Upload done. {ok}/{len(files)} succeeded.")

if __name__ == "__main__":
    main()
