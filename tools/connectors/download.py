"""Download a pinned Linux CLI, checking the release digest before extraction."""
import hashlib
import pathlib
import sys
import tarfile
import urllib.request

tool, arch = sys.argv[1:]
releases = {
    "steampipe": ("turbot/steampipe/releases/download/v2.6.0/steampipe_linux_", {
        "arm64": ("arm64", "6b7fb08e43580c837d6201762a9379de00b9cd72567e0401cce1863149c16400"),
        "amd64": ("amd64", "786149cb4b43aca42e90c2a5f13072af36e0c4ac2d491274da58dcbaa943a50e"),
    }),
    "pawrly": ("CITGuru/pawrly/releases/download/v0.1.0/pawrly-", {
        "arm64": ("aarch64-unknown-linux-gnu", "3d3272282f6780a422f3e2a0aa87b41273f46e7e8ee7111c656a3d804e9e0b80"),
        "amd64": ("x86_64-unknown-linux-gnu", "a75b999921bf94104f739c9d5235b96d4dd464f1183c62ad28176f74d995d070"),
    }),
}
prefix, builds = releases[tool]
platform, expected = builds[arch]
archive, _ = urllib.request.urlretrieve(f"https://github.com/{prefix}{platform}.tar.gz")
with open(archive, "rb") as f:
    if hashlib.file_digest(f, "sha256").hexdigest() != expected:
        raise ValueError(f"{tool} SHA-256 mismatch")
with tarfile.open(archive) as tar:
    entry = next(m for m in tar if m.isfile() and pathlib.Path(m.name).name == tool)
    dest = pathlib.Path("/usr/local/bin") / tool
    dest.write_bytes(tar.extractfile(entry).read())
    dest.chmod(0o755)
