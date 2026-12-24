#!/usr/bin/env bash
# Measure compressed rootfs size, extracted regular-file size, and 2 GiB RAM headroom.
set -euo pipefail
TAR_XZ="${1:?usage: measure-p15-ram.sh <rootfs.tar.xz>}"
OUT_JSON="${2:-p15-memory-report.json}"

python3 - "${TAR_XZ}" "${OUT_JSON}" <<'PY'
import json, pathlib, subprocess, sys, tarfile

tar_path = pathlib.Path(sys.argv[1])
out_path = pathlib.Path(sys.argv[2])
comp_bytes = tar_path.stat().st_size

with open("/dev/null", "wb") as dn:
    res = subprocess.run(["xz", "-dc", str(tar_path)], stdout=dn, check=True)

extracted_bytes = 0
with tarfile.open(tar_path, "r:xz") as tf:
    for m in tf.getmembers():
        if m.isfile():
            extracted_bytes += m.size

report = {
    "archive": tar_path.name,
    "compressed_bytes": comp_bytes,
    "compressed_mib": round(comp_bytes / (1024 * 1024), 2),
    "extracted_file_bytes": extracted_bytes,
    "extracted_mib": round(extracted_bytes / (1024 * 1024), 2),
    "xz_verify_rc": res.returncode,
    "ram_2gib_headroom_est_mib": round(1800 - (extracted_bytes / (1024 * 1024)) - 120, 1),
}
out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
print(json.dumps(report, indent=2))
PY
