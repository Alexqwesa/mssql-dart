#!/usr/bin/env bash
# Usage: bash .github/tests/linux_glibc_236.sh path/to/mssql-tls-linux-x64.zip
set -euo pipefail

# Load the bytes shipped to consumers in a separate runtime from the builder.
unzip -p "${1:?expected the Linux x64 release zip}" libmssql_tls.so |
  docker run --rm -i --network none --platform linux/amd64 \
    python:3.12-slim-bookworm python -c '
import ctypes
import os
import shutil
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

libc = os.confstr("CS_GNU_LIBC_VERSION")
if libc != "glibc 2.36":
    sys.exit(f"Expected glibc 2.36, found {libc}")

with TemporaryDirectory() as directory:
    path = Path(directory) / "libmssql_tls.so"
    with path.open("wb") as library:
        shutil.copyfileobj(sys.stdin.buffer, library)
    helper = ctypes.CDLL(str(path), mode=os.RTLD_NOW)
    helper.mssql_tls_openssl_version.restype = ctypes.c_char_p
    version = helper.mssql_tls_openssl_version()
    if not version:
        sys.exit("Packaged helper returned no OpenSSL version")
    print(f"Loaded libmssql_tls.so on {libc}: {version.decode()}")
'
