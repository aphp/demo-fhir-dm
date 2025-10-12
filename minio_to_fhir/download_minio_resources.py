#!/usr/bin/env python3
import os, json, pathlib, boto3, urllib.parse
from botocore.config import Config

DOWNLOAD_DIR = pathlib.Path("_downloaded_ndjson")
VALID_EXT = {".ndjson"}

def _normalize_endpoint(url: str) -> str:
    parsed = urllib.parse.urlparse(url)
    host = parsed.hostname or ""
    if "_" in host:
        fixed_host = host.replace("_", "-")
        netloc = fixed_host
        if parsed.port:
            netloc = f"{fixed_host}:{parsed.port}"
        parsed = parsed._replace(netloc=netloc)
        return urllib.parse.urlunparse(parsed)
    return url

def s3_client_from_env():
    endpoint = os.getenv("MINIO_ENDPOINT", "http://data-platform-minio-s3:9000")
    endpoint = _normalize_endpoint(endpoint)
    return boto3.client(
        "s3",
        endpoint_url=endpoint,
        aws_access_key_id=os.getenv("MINIO_ACCESS_KEY", "minioadmin"),
        aws_secret_access_key=os.getenv("MINIO_SECRET_KEY", "minioadmin123"),
        config=Config(s3={"addressing_style":"path"}, signature_version="s3v4"),
        region_name="us-east-1",
    )

def main():
    bucket = os.getenv("MINIO_BUCKET", "mimic-fhir-demo")
    prefix = os.getenv("MINIO_PREFIX", "mimic-on-fhir-2.1.0/fhir").rstrip("/")
    s3 = s3_client_from_env()

    print("Listing s3://%s/%s …" % (bucket, prefix))
    DOWNLOAD_DIR.mkdir(exist_ok=True)
    paginator = s3.get_paginator("list_objects_v2")

    total = 0
    for page in paginator.paginate(Bucket=bucket, Prefix=prefix + "/"):
        for obj in page.get("Contents", []):
            key = obj["Key"]
            name = key.rsplit("/", 1)[-1]
            if pathlib.Path(name).suffix.lower() not in VALID_EXT:
                continue
            dest = DOWNLOAD_DIR / name
            print(f"→ Download {key} -> {dest}")
            s3.download_file(bucket, key, str(dest))
            total += 1

    print(f"Done. {total} file(s) downloaded into {DOWNLOAD_DIR}")

if __name__ == "__main__":
    main()
