#!/usr/bin/env bash
# CyberDeck OS: Fail-closed ARM64 cross-compile orchestrator for tablet-tbx304l (Phase 12).
#
# Safety guarantees:
#   - Compilation ONLY on native Linux with a verified aarch64 cross toolchain.
#   - REFUSES build while upstream commits or boot-header fields in
#     device/lenovo-tbx304l/board/hardware.json remain null or verified: false.
#   - Rejects any x86_64 / amd64 / linux-image-amd64 target leakage.
#   - Validates built outputs with file and readelf on Linux (AArch64 only).
#   - Always sets hardware_boot to "NOT_STARTED" and allow_flash to false.
#   - Leaves final Android boot-image packaging BLOCKED pending verified tooling.
#   - Never emits or executes flashing, erase, unlock, or raw block-write commands.
#   - Never invokes WSL or Docker Desktop.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/linux/common.sh
source "${SCRIPT_DIR}/common.sh"

REPO_ROOT="$(cb_repo_root)"
DEFAULT_TARGET="tablet-tbx304l"
DEFAULT_ARCH="arm64"
DEFAULT_HW_JSON="${REPO_ROOT}/device/lenovo-tbx304l/board/hardware.json"
DEFAULT_TARGET_TOML="${REPO_ROOT}/config/targets/tablet-tbx304l.toml"
DEFAULT_FRAGMENT="${REPO_ROOT}/device/lenovo-tbx304l/kernel/cyberdeck-diag.fragment.conf"
DEFAULT_DIAG_INIT="${REPO_ROOT}/distro/init/tablet-diag-init.sh"

TARGET_ID="${DEFAULT_TARGET}"
DEBIAN_ARCH="${DEFAULT_ARCH}"
HW_JSON="${DEFAULT_HW_JSON}"
TARGET_TOML="${DEFAULT_TARGET_TOML}"
CONFIG_FRAGMENT="${DEFAULT_FRAGMENT}"
KERNEL_SRC=""
DEFCONFIG=""
DTS_RELPATH=""
OUT_DIR=""
INITRAMFS_ROOT=""
JOBS="${CYBERDECK_JOBS:-2}"
CHECK_ONLY=0

declare -a PYTHON_CMD=()

usage() {
    cat <<'EOF'
Usage: build-tablet-candidate.sh [options]

Fail-closed ARM64 cross-compile orchestrator for Lenovo TB-X304L (Phase 12).
Refuses compilation while hardware.json has null/unverified commits or boot header
fields, on non-Linux hosts, or when any x86_64/amd64 leakage is detected.

Options:
  --target <id>               Must be tablet-tbx304l (default: tablet-tbx304l)
  --arch <arch>               Must be arm64 or aarch64 (default: arm64)
  --hardware-json <path>      Path to hardware.json evidence manifest
  --target-toml <path>        Path to tablet-tbx304l.toml target config
  --config-fragment <path>    Path to kernel config fragment
  --kernel-src <dir>          Pinned msm89x7-mainline/linux source directory
  --defconfig <name>          Verified upstream ARM64 defconfig name
  --dts-name <relpath>        Verified board DTS path under arch/arm64/boot/dts/
  --initramfs-root <dir>      Optional verified ARM64 initramfs staging directory
  --out <dir>                 Output directory for raw ARM64 build artifacts
  --jobs <n>                  Parallel make jobs (1..16, default: 2)
  --check-only                Run fail-closed preflight checks only
  -h, --help                  Show this help and exit
EOF
}

resolve_python() {
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import json' >/dev/null 2>&1; then
        PYTHON_CMD=(python3)
        return 0
    fi
    if command -v python >/dev/null 2>&1 && python -c 'import json' >/dev/null 2>&1; then
        PYTHON_CMD=(python)
        return 0
    fi
    if command -v py >/dev/null 2>&1 && py -3 -c 'import json' >/dev/null 2>&1; then
        PYTHON_CMD=(py -3)
        return 0
    fi
    cb_die "Python 3 interpreter with json support is required for fail-closed validation."
}

to_python_path() {
    local input_path="$1"
    local os_name
    os_name="$(uname -s 2>/dev/null || printf 'unknown')"
    case "${os_name}" in
        MINGW*|MSYS*|CYGWIN*)
            if command -v cygpath >/dev/null 2>&1; then
                cygpath -w -- "${input_path}"
                return 0
            fi
            ;;
    esac
    printf '%s' "${input_path}"
}

reject_x86_leakage_value() {
    local label="$1"
    local val="$2"
    local lower
    lower="$(printf '%s' "${val}" | tr '[:upper:]' '[:lower:]')"
    case "${lower}" in
        *x86_64*|*x86-64*|*amd64*|*i386*|*i686*|*virtual-x86*|*linux-image-amd64*)
            cb_die "TARGET_LEAKAGE_REJECTED: ${label} contains forbidden x86/amd64 token: ${val}"
            ;;
    esac
}

validate_args_no_leakage() {
    reject_x86_leakage_value "target" "${TARGET_ID}"
    reject_x86_leakage_value "arch" "${DEBIAN_ARCH}"

    if [[ "${TARGET_ID}" != "tablet-tbx304l" ]]; then
        cb_die "TARGET_REJECTED: expected 'tablet-tbx304l', got '${TARGET_ID}'."
    fi
    case "${DEBIAN_ARCH}" in
        arm64|aarch64) ;;
        *)
            cb_die "ARCH_REJECTED: expected 'arm64' or 'aarch64', got '${DEBIAN_ARCH}'."
            ;;
    esac

    cb_require_positive_int "jobs" "${JOBS}" 1 16

    if [[ -n "${DEFCONFIG}" ]]; then
        reject_x86_leakage_value "defconfig" "${DEFCONFIG}"
        if [[ ! "${DEFCONFIG}" =~ ^[a-z0-9][a-z0-9_.-]{0,63}_defconfig$ ]]; then
            cb_die "INVALID_DEFCONFIG: '${DEFCONFIG}' must match ^[a-z0-9][a-z0-9_.-]{0,63}_defconfig$"
        fi
    fi

    if [[ -n "${DTS_RELPATH}" ]]; then
        reject_x86_leakage_value "dts-name" "${DTS_RELPATH}"
        cb_require_safe_relpath "${DTS_RELPATH}"
        if [[ "${DTS_RELPATH}" != *.dts ]]; then
            cb_die "INVALID_DTS: '${DTS_RELPATH}' must end with .dts"
        fi
        local lower_dts
        lower_dts="$(printf '%s' "${DTS_RELPATH}" | tr '[:upper:]' '[:lower:]')"
        case "${lower_dts}" in
            *tb-x304f*|*tbx304f*|*apq8017*|*msm8953*)
                cb_die "BOARD_MISMATCH_REJECTED: '${DTS_RELPATH}' references a different SoC/variant than TB-X304L (MSM8917)."
                ;;
        esac
    fi

    if [[ -f "${CONFIG_FRAGMENT}" ]]; then
        local frag_hit=""
        frag_hit="$(grep -inE '(x86_64|x86-64|amd64|linux-image-amd64|virtual-x86_64|CONFIG_X86)' -- "${CONFIG_FRAGMENT}" || true)"
        if [[ -n "${frag_hit}" ]]; then
            cb_die "TARGET_LEAKAGE_REJECTED: config fragment '${CONFIG_FRAGMENT}' references x86/amd64 tokens."
        fi
    fi
}

validate_target_toml() {
    cb_require_file "${TARGET_TOML}"
    local py_toml
    py_toml="$(to_python_path "${TARGET_TOML}")"
    "${PYTHON_CMD[@]}" - "${py_toml}" <<'PY'
import sys
import tomllib
from pathlib import Path

path = Path(sys.argv[1])
data = tomllib.loads(path.read_text(encoding="utf-8"))
errors = []

if data.get("schema_version") != 1:
    errors.append(f"schema_version must be 1, got {data.get('schema_version')!r}")
if data.get("target_id") != "tablet-tbx304l":
    errors.append(f"target_id must be 'tablet-tbx304l', got {data.get('target_id')!r}")
if data.get("architecture") != "aarch64":
    errors.append(f"architecture must be 'aarch64', got {data.get('architecture')!r}")
if data.get("debian_arch") != "arm64":
    errors.append(f"debian_arch must be 'arm64', got {data.get('debian_arch')!r}")
if data.get("gnu_triple") != "aarch64-linux-gnu":
    errors.append(f"gnu_triple must be 'aarch64-linux-gnu', got {data.get('gnu_triple')!r}")
safety = data.get("safety") or {}
if safety.get("allow_flash") is not False:
    errors.append("safety.allow_flash must remain false during Phase 12 compilation")

raw_lower = path.read_text(encoding="utf-8").lower()
for bad in ("x86_64", "amd64", "linux-image-amd64", "virtual-x86_64"):
    if bad in raw_lower:
        errors.append(f"forbidden token {bad!r} found in target TOML")

if errors:
    for err in errors:
        print(f"TARGET_TOML_INVALID: {err}", file=sys.stderr)
    raise SystemExit(2)
PY
}

validate_hardware_json() {
    cb_require_file "${HW_JSON}"
    local py_hw
    py_hw="$(to_python_path "${HW_JSON}")"
    "${PYTHON_CMD[@]}" - "${py_hw}" <<'PY'
import json
import re
import sys
from pathlib import Path

SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
FORBIDDEN_TOKENS = ("x86_64", "x86-64", "amd64", "linux-image-amd64", "virtual-x86_64")

def reject_dups(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError(f"duplicate JSON key: {k!r}")
        obj[k] = v
    return obj

path = Path(sys.argv[1])
raw_text = path.read_text(encoding="utf-8")
try:
    data = json.loads(raw_text, object_pairs_hook=reject_dups)
except (json.JSONDecodeError, ValueError) as exc:
    print(f"HARDWARE_JSON_INVALID: {exc}", file=sys.stderr)
    raise SystemExit(2)

if not isinstance(data, dict):
    print("HARDWARE_JSON_INVALID: root must be a JSON object", file=sys.stderr)
    raise SystemExit(2)

errors = []

raw_lower = raw_text.lower()
for tok in FORBIDDEN_TOKENS:
    if tok in raw_lower:
        errors.append(f"TARGET_LEAKAGE: forbidden token {tok!r} present in hardware.json")

if data.get("schema_version") != 1:
    errors.append(f"schema_version must be 1, got {data.get('schema_version')!r}")
if data.get("target_id") != "tablet-tbx304l":
    errors.append(f"target_id must be 'tablet-tbx304l', got {data.get('target_id')!r}")
if data.get("allow_flash") is not False:
    errors.append("allow_flash must be false for Phase 12 offline/compilation builds")

def require_verified_field(section_name, section, field, expected=None, positive_int=False):
    entry = section.get(field) if isinstance(section, dict) else None
    if not isinstance(entry, dict):
        errors.append(f"UNVERIFIED: {section_name}.{field} missing")
        return
    val = entry.get("value")
    ver = entry.get("verified")
    if ver is not True:
        errors.append(f"UNVERIFIED: {section_name}.{field}.verified is {ver!r}")
    if val is None or val == "":
        errors.append(f"NULL_FIELD: {section_name}.{field}.value is null/empty")
        return
    if expected is not None and val != expected:
        errors.append(f"MISMATCH: {section_name}.{field}.value expected {expected!r}, got {val!r}")
    if positive_int:
        if isinstance(val, bool) or not isinstance(val, int) or val <= 0:
            errors.append(f"INVALID_INT: {section_name}.{field}.value must be a positive integer")

device = data.get("device") or {}
require_verified_field("device", device, "model", expected="TB-X304L")
require_verified_field("device", device, "soc", expected="MSM8917")
require_verified_field("device", device, "cpu_arch", expected="aarch64")

boot_chain = data.get("boot_chain") or {}
require_verified_field("boot_chain", boot_chain, "boot_header_version")
require_verified_field("boot_chain", boot_chain, "page_size_bytes", positive_int=True)
require_verified_field("boot_chain", boot_chain, "kernel_offset")
require_verified_field("boot_chain", boot_chain, "ramdisk_offset")
require_verified_field("boot_chain", boot_chain, "tags_offset")
require_verified_field("boot_chain", boot_chain, "dtb_arrangement")
require_verified_field("boot_chain", boot_chain, "stock_cmdline")

partitions = data.get("partitions") or {}
if partitions.get("gpt_verified") is not True:
    errors.append(f"UNVERIFIED: partitions.gpt_verified is {partitions.get('gpt_verified')!r}")
require_verified_field("partitions", partitions, "boot_size_bytes", positive_int=True)

sources = data.get("upstream_sources")
if not isinstance(sources, list) or not sources:
    errors.append("UNVERIFIED: upstream_sources list missing or empty")
    sources = []

required_source_needles = (
    ("msm89x7-mainline/linux", "kernel"),
    ("msm8916-mainline/lk2nd", "lk2nd"),
)
for needle, label in required_source_needles:
    matches = [s for s in sources if isinstance(s, dict) and needle in str(s.get("name", ""))]
    if not matches:
        errors.append(f"UNVERIFIED: required upstream source {needle!r} ({label}) missing")
        continue
    src = matches[0]
    commit = src.get("commit")
    ver = src.get("verified")
    if ver is not True:
        errors.append(f"UNVERIFIED: upstream_sources[{needle}].verified is {ver!r}")
    if not isinstance(commit, str) or not SHA1_RE.fullmatch(commit):
        errors.append(f"UNVERIFIED_COMMIT: upstream_sources[{needle}].commit is {commit!r} (expected 40-hex SHA)")

if errors:
    print("BUILD_REFUSED: hardware.json failed fail-closed verification:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    raise SystemExit(2)

print("HARDWARE_JSON_VERIFIED")
PY
}

read_pinned_commit() {
    local needle="$1"
    local py_hw
    py_hw="$(to_python_path "${HW_JSON}")"
    "${PYTHON_CMD[@]}" - "${py_hw}" "${needle}" <<'PY'
import json
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
needle = sys.argv[2]
for src in data.get("upstream_sources", []):
    if isinstance(src, dict) and needle in str(src.get("name", "")):
        commit = src.get("commit")
        if isinstance(commit, str) and commit:
            print(commit)
            raise SystemExit(0)
raise SystemExit(1)
PY
}

require_linux_cross_tools() {
    local tool
    for tool in aarch64-linux-gnu-gcc dtc file readelf make cpio gzip sha256sum git python3; do
        cb_require_cmd "${tool}"
    done
}

verify_arm64_kernel_output() {
    local image_path="$1"
    cb_require_file "${image_path}"
    local file_desc
    file_desc="$(file -b -- "${image_path}")"
    cb_log "Kernel Image file output: ${file_desc}"
    if [[ "${file_desc}" == *"x86"* || "${file_desc}" == *"i386"* || "${file_desc}" == *"amd64"* ]]; then
        cb_die "OUTPUT_ARCH_REJECTED: kernel Image reports non-ARM64 type: ${file_desc}"
    fi
    if [[ "${file_desc}" != *"ARM aarch64"* && "${file_desc}" != *"aarch64"* ]]; then
        cb_die "OUTPUT_ARCH_REJECTED: kernel Image does not identify as ARM aarch64: ${file_desc}"
    fi
}

verify_dtb_output() {
    local dtb_path="$1"
    cb_require_file "${dtb_path}"
    local file_desc
    file_desc="$(file -b -- "${dtb_path}")"
    cb_log "DTB file output: ${file_desc}"
    if [[ "${file_desc}" != *"Device Tree Blob"* ]]; then
        cb_die "OUTPUT_DTB_REJECTED: unexpected DTB file type: ${file_desc}"
    fi
    local decoded
    decoded="$(dtc -I dtb -O dts -- "${dtb_path}" 2>&1 >/dev/null)" || cb_die "OUTPUT_DTB_REJECTED: dtc failed to parse ${dtb_path}"
    if [[ -n "${decoded}" ]]; then
        cb_warn "dtc reported warnings while inspecting ${dtb_path}: ${decoded}"
    fi
}

verify_initramfs_staging_arm64() {
    local staging="$1"
    cb_require_dir "${staging}"
    cb_require_file "${staging}/init"
    local entry file_desc readelf_hdr
    while IFS= read -r -d '' entry; do
        file_desc="$(file -b -- "${entry}")"
        if [[ "${file_desc}" == ELF* ]]; then
            readelf_hdr="$(readelf -h -- "${entry}")"
            if [[ "${readelf_hdr}" != *"AArch64"* ]]; then
                cb_die "OUTPUT_ARCH_REJECTED: non-AArch64 ELF inside initramfs staging: ${entry} (${file_desc})"
            fi
            if [[ "${readelf_hdr}" == *"X86-64"* || "${readelf_hdr}" == *"Intel 80386"* ]]; then
                cb_die "OUTPUT_ARCH_REJECTED: x86 ELF leaked into ARM64 initramfs staging: ${entry}"
            fi
        fi
    done < <(find "${staging}" -type f -print0)
}

write_manifest_and_sums() {
    local out_dir="$1"
    local kernel_commit="$2"
    local lk2nd_commit="$3"
    local gcc_ver="$4"
    local dtc_ver="$5"
    local dtb_basename="$6"
    local has_initramfs="$7"

    "${PYTHON_CMD[@]}" - "${out_dir}" "${kernel_commit}" "${lk2nd_commit}" "${gcc_ver}" "${dtc_ver}" "${dtb_basename}" "${has_initramfs}" <<'PY'
import datetime
import hashlib
import json
import sys
from pathlib import Path

out_dir = Path(sys.argv[1])
kernel_commit = sys.argv[2]
lk2nd_commit = sys.argv[3]
gcc_ver = sys.argv[4]
dtc_ver = sys.argv[5]
dtb_basename = sys.argv[6]
has_initramfs = sys.argv[7] == "1"

payloads = ["Image", dtb_basename, "kernel.config", "build.log"]
if has_initramfs:
    payloads.append("initramfs.cpio.gz")

files = []
sums_lines = []
for name in payloads:
    p = out_dir / name
    data = p.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    files.append({"name": name, "size_bytes": len(data), "sha256": digest})
    sums_lines.append(f"{digest}  {name}")

manifest = {
    "schema_version": 1,
    "target": "tablet-tbx304l",
    "architecture": "aarch64",
    "debian_arch": "arm64",
    "gnu_triple": "aarch64-linux-gnu",
    "built_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "source_commit": kernel_commit,
    "lk2nd_commit": lk2nd_commit,
    "toolchain": {
        "gcc": gcc_ver,
        "dtc": dtc_ver,
    },
    "allow_flash": False,
    "files": files,
    "verification": {
        "build": "PASS",
        "boot_image_packaging": "BLOCKED",
        "vm_boot": "NOT_APPLICABLE",
        "hardware_boot": "NOT_STARTED",
    },
}

(out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8", newline="\n")
(out_dir / "SHA256SUMS").write_text("\n".join(sums_lines) + "\n", encoding="utf-8", newline="\n")
PY
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --target)
                [[ $# -ge 2 ]] || cb_die "Missing value for --target"
                TARGET_ID="$2"
                shift 2
                ;;
            --arch)
                [[ $# -ge 2 ]] || cb_die "Missing value for --arch"
                DEBIAN_ARCH="$2"
                shift 2
                ;;
            --hardware-json)
                [[ $# -ge 2 ]] || cb_die "Missing value for --hardware-json"
                HW_JSON="$2"
                shift 2
                ;;
            --target-toml)
                [[ $# -ge 2 ]] || cb_die "Missing value for --target-toml"
                TARGET_TOML="$2"
                shift 2
                ;;
            --config-fragment)
                [[ $# -ge 2 ]] || cb_die "Missing value for --config-fragment"
                CONFIG_FRAGMENT="$2"
                shift 2
                ;;
            --kernel-src)
                [[ $# -ge 2 ]] || cb_die "Missing value for --kernel-src"
                KERNEL_SRC="$2"
                shift 2
                ;;
            --defconfig)
                [[ $# -ge 2 ]] || cb_die "Missing value for --defconfig"
                DEFCONFIG="$2"
                shift 2
                ;;
            --dts-name)
                [[ $# -ge 2 ]] || cb_die "Missing value for --dts-name"
                DTS_RELPATH="$2"
                shift 2
                ;;
            --initramfs-root)
                [[ $# -ge 2 ]] || cb_die "Missing value for --initramfs-root"
                INITRAMFS_ROOT="$2"
                shift 2
                ;;
            --out)
                [[ $# -ge 2 ]] || cb_die "Missing value for --out"
                OUT_DIR="$2"
                shift 2
                ;;
            --jobs)
                [[ $# -ge 2 ]] || cb_die "Missing value for --jobs"
                JOBS="$2"
                shift 2
                ;;
            --check-only)
                CHECK_ONLY=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                cb_die "Unknown option: $1 (use --help for usage)"
                ;;
        esac
    done
}

main() {
    parse_args "$@"
    validate_args_no_leakage
    resolve_python
    validate_target_toml
    validate_hardware_json

    # Native Linux host required for ARM64 cross-compilation; never invoke WSL/Docker.
    cb_require_linux
    require_linux_cross_tools

    if (( CHECK_ONLY == 1 )); then
        cb_log "PREFLIGHT_OK: verified hardware.json, native Linux host, and ARM64 cross tools present."
        cb_log "NOTE: hardware_boot remains NOT_STARTED; final boot-image packaging remains BLOCKED."
        exit 0
    fi

    cb_require_nonempty "--kernel-src" "${KERNEL_SRC}"
    cb_require_nonempty "--defconfig" "${DEFCONFIG}"
    cb_require_nonempty "--dts-name" "${DTS_RELPATH}"
    cb_require_nonempty "--out" "${OUT_DIR}"

    cb_require_dir "${KERNEL_SRC}"
    cb_require_file "${CONFIG_FRAGMENT}"
    cb_require_file "${DEFAULT_DIAG_INIT}"
    cb_require_not_root_target "--out" "${OUT_DIR}"

    local pinned_kernel_commit pinned_lk2nd_commit actual_head
    pinned_kernel_commit="$(read_pinned_commit "msm89x7-mainline/linux")"
    pinned_lk2nd_commit="$(read_pinned_commit "msm8916-mainline/lk2nd")"
    actual_head="$(git -C "${KERNEL_SRC}" rev-parse HEAD)"
    if [[ "${actual_head}" != "${pinned_kernel_commit}" ]]; then
        cb_die "COMMIT_MISMATCH: kernel-src HEAD (${actual_head}) != pinned commit (${pinned_kernel_commit})"
    fi

    cb_require_file "${KERNEL_SRC}/arch/arm64/boot/dts/${DTS_RELPATH}"
    cb_require_file "${KERNEL_SRC}/scripts/kconfig/merge_config.sh"

    mkdir -p -- "${OUT_DIR}"
    cb_warn_if_non_native_fs "${OUT_DIR}"

    local kbuild_dir="${OUT_DIR}/kbuild"
    local build_log="${OUT_DIR}/build.log"
    mkdir -p -- "${kbuild_dir}"
    local dtb_rel="${DTS_RELPATH%.dts}.dtb"
    local dtb_base
    dtb_base="$(basename -- "${dtb_rel}")"

    local gcc_ver dtc_ver
    gcc_ver="$(aarch64-linux-gnu-gcc --version | head -n 1)"
    dtc_ver="$(dtc --version | head -n 1)"

    {
        cb_log "Starting ARM64 raw candidate build (target=${TARGET_ID}, commit=${pinned_kernel_commit})"
        cb_log "Compiler: ${gcc_ver}"
        cb_log "DTC: ${dtc_ver}"
        cb_log "hardware_boot=NOT_STARTED allow_flash=false"

        make -C "${KERNEL_SRC}" O="${kbuild_dir}" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- "${DEFCONFIG}"
        ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
            "${KERNEL_SRC}/scripts/kconfig/merge_config.sh" -m -O "${kbuild_dir}" \
            "${kbuild_dir}/.config" "${CONFIG_FRAGMENT}"
        make -C "${KERNEL_SRC}" O="${kbuild_dir}" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig

        if grep -qE '^CONFIG_X86(_64)?=' -- "${kbuild_dir}/.config"; then
            cb_die "TARGET_LEAKAGE_REJECTED: generated .config enabled x86 options."
        fi

        make -C "${KERNEL_SRC}" O="${kbuild_dir}" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
            -j"${JOBS}" Image "${dtb_rel}"
    } 2>&1 | tee "${build_log}"

    cp -- "${kbuild_dir}/arch/arm64/boot/Image" "${OUT_DIR}/Image"
    cp -- "${kbuild_dir}/arch/arm64/boot/dts/${dtb_rel}" "${OUT_DIR}/${dtb_base}"
    cp -- "${kbuild_dir}/.config" "${OUT_DIR}/kernel.config"

    verify_arm64_kernel_output "${OUT_DIR}/Image"
    verify_dtb_output "${OUT_DIR}/${dtb_base}"

    local has_initramfs="0"
    if [[ -n "${INITRAMFS_ROOT}" ]]; then
        verify_initramfs_staging_arm64 "${INITRAMFS_ROOT}"
        (
            cd "${INITRAMFS_ROOT}"
            find . -print0 | LC_ALL=C sort -z | cpio --null -o -H newc | gzip -n > "${OUT_DIR}/initramfs.cpio.gz"
        )
        has_initramfs="1"
    fi

    write_manifest_and_sums "${OUT_DIR}" "${pinned_kernel_commit}" "${pinned_lk2nd_commit}" \
        "${gcc_ver}" "${dtc_ver}" "${dtb_base}" "${has_initramfs}"

    cb_log "Raw ARM64 candidate artifacts written to ${OUT_DIR}."
    cb_log "boot_image_packaging=BLOCKED hardware_boot=NOT_STARTED allow_flash=false"
}

main "$@"
