"""Optional Linux x86-64 compatibility for hosts with glibc older than 2.35.

Places a verified Debian user-space loader under this test's node_modules.
Only the Anvil subprocess uses it. No global installation or ELF modification.
"""

import argparse
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from subprocess import run
from tarfile import open as open_tar
from urllib.request import urlopen
from tempfile import TemporaryDirectory

URL = "https://deb.debian.org/debian/pool/main/g/glibc/libc6_2.36-9+deb12u14_amd64.deb"
EXPECTED = "ba4f88f73dbc3ae9055f3c20f4523bfdbaf1ad13ff95e258924f77d20b4fbedf"
DEST = Path(__file__).resolve().parent / "node_modules" / ".anvil-runtime"
LIBS = ["ld-linux-x86-64.so.2", "libc.so.6", "libm.so.6"]


def prepare(data: bytes) -> None:
    if sha256(data).hexdigest() != EXPECTED:
        raise ValueError("Unexpected SHA-256 for libc6")
    with TemporaryDirectory() as temp:
        path = Path(temp) / "libc6.deb"
        path.write_bytes(data)
        result = run(["ar", "p", path, "data.tar.xz"], check=True, capture_output=True)
    DEST.mkdir(parents=True, exist_ok=True)
    with open_tar(fileobj=BytesIO(result.stdout), mode="r:xz") as archive:
        for name in LIBS:
            src = archive.extractfile("./lib/x86_64-linux-gnu/" + name)
            if src is None:
                raise ValueError("Missing library " + name)
            dst = DEST / name
            dst.write_bytes(src.read())
            dst.chmod(0o755)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("deb", type=Path, nargs="?", help="local .deb instead of downloading")
    args = parser.parse_args()
    if args.deb:
        prepare(args.deb.read_bytes())
    else:
        with urlopen(URL, timeout=60) as response:
            prepare(response.read())
    print("Anvil's isolated libc runtime is ready")
