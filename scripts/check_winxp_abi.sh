#!/usr/bin/env bash
# Gate for Windows XP SP3 (NT 5.1) PE32 (ia32 / i686) artifacts.
# Fails if any PE executable, DLL, or .node addon:
#   - is PE32+ (x86_64) instead of PE32 (i386),
#   - declares a PE subsystem or OS version newer than 5.1 (Windows XP),
#   - statically imports a Vista+/Win7+/Win8+/UCRT DLL (api-ms-win-*,
#     ext-ms-win-*, ucrtbase.dll, bcrypt.dll, bcryptprimitives.dll,
#     kernelbase.dll, shcore.dll, combase.dll, ncrypt.dll, dwmapi.dll,
#     wevtapi.dll, wer.dll, icu*.dll) or dynamic winwrap.dll,
#   - statically imports any Vista+ secure CRT (*_s) function from msvcrt.dll, or
#   - statically imports a known Vista/Win7/Win8+ symbol from a system DLL
#     (SRWLOCK, ConditionVariable, InitializeCriticalSectionEx, InitOnce*,
#     Fls*, *Threadpool*, GetTickCount64, CancelIoEx, CompareStringEx,
#     WSAPoll, InetPton*, if_nametoindex, RegLoadMUIString*, SHGetKnownFolderPath,
#     WaitOnAddress, PathCch*, etc.).
#
# Usage: check_winxp_abi.sh <file|dir>...
#   Directories are searched recursively (following symlinks); non-PE files
#   are skipped. Delay-loaded DLLs are intentionally ignored (Electron and
#   N-API addons delay-load host/optional DLLs).
set -euo pipefail

if [[ $# -lt 1 ]]; then
    awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0" >&2
    exit 2
fi

python3 - "$@" <<'PY'
import os
import struct
import sys
from pathlib import Path

FORBIDDEN_DLL_PREFIXES = (
    "api-ms-win-",
    "ext-ms-win-",
)

FORBIDDEN_DLLS = {
    "ucrtbase.dll",
    "bcrypt.dll",
    "bcryptprimitives.dll",
    "kernelbase.dll",
    "shcore.dll",
    "combase.dll",
    "ncrypt.dll",
    "dwmapi.dll",
    "wevtapi.dll",
    "wer.dll",
    "icu.dll",
    "icuuc.dll",
    "icuin.dll",
    "winwrap.dll",
}

FORBIDDEN_POST_XP_PREFIXES = (
    "AcquireSRWLock",
    "ReleaseSRWLock",
    "TryAcquireSRWLock",
    "InitializeSRWLock",
    "InitOnce",
    "K32",
    "PathCch",
)

FORBIDDEN_POST_XP_SYMBOLS = {
    # Vista+ synchronization / TLS-FLS / threadpool
    "InitializeConditionVariable",
    "SleepConditionVariableCS",
    "SleepConditionVariableSRW",
    "WakeConditionVariable",
    "WakeAllConditionVariable",
    "InitializeCriticalSectionEx",
    "FlsAlloc",
    "FlsFree",
    "FlsGetValue",
    "FlsSetValue",
    "CreateThreadpool",
    "CloseThreadpool",
    "CreateThreadpoolWork",
    "SubmitThreadpoolWork",
    "WaitForThreadpoolWorkCallbacks",
    "CloseThreadpoolWork",
    "CreateThreadpoolTimer",
    "SetThreadpoolTimer",
    "WaitForThreadpoolTimerCallbacks",
    "CloseThreadpoolTimer",
    "CreateThreadpoolWait",
    "SetThreadpoolWait",
    "WaitForThreadpoolWaitCallbacks",
    "CloseThreadpoolWait",
    "CreateThreadpoolIo",
    "StartThreadpoolIo",
    "CancelThreadpoolIo",
    "WaitForThreadpoolIoCallbacks",
    "CloseThreadpoolIo",
    "CreateThreadpoolCleanupGroup",
    "CloseThreadpoolCleanupGroup",
    "CloseThreadpoolCleanupGroupMembers",
    "SetThreadpoolThreadMaximum",
    "SetThreadpoolThreadMinimum",
    "TrySubmitThreadpoolCallback",
    "CallbackMayRunLong",
    # Vista+ kernel32
    "GetTickCount64",
    "CancelIoEx",
    "CancelSynchronousIo",
    "CreateSymbolicLinkA",
    "CreateSymbolicLinkW",
    "GetFinalPathNameByHandleA",
    "GetFinalPathNameByHandleW",
    "SetFileInformationByHandle",
    "GetFileInformationByHandleEx",
    "OpenFileById",
    "ReOpenFile",
    "CompareStringEx",
    "LCMapStringEx",
    "LCIDToLocaleName",
    "LocaleNameToLCID",
    "GetLocaleInfoEx",
    "GetDateFormatEx",
    "GetTimeFormatEx",
    "GetUserDefaultLocaleName",
    "GetSystemDefaultLocaleName",
    "GetUserPreferredUILanguages",
    "SetThreadErrorMode",
    "GetErrorMode",
    "GetProductInfo",
    "GetFileSizeEx",
    "QueryFullProcessImageNameA",
    "QueryFullProcessImageNameW",
    "SetProcessDEPPolicy",
    "AddDllDirectory",
    "RemoveDllDirectory",
    "SetDefaultDllDirectories",
    "CreateEventExA",
    "CreateEventExW",
    "CreateMutexExA",
    "CreateMutexExW",
    "CreateSemaphoreExA",
    "CreateSemaphoreExW",
    "CreateWaitableTimerExA",
    "CreateWaitableTimerExW",
    "GetQueuedCompletionStatusEx",
    "InitializeProcThreadAttributeList",
    "UpdateProcThreadAttribute",
    "DeleteProcThreadAttributeList",
    # Vista+ ws2_32 / iphlpapi / advapi32 / shell32
    "WSAPoll",
    "inet_pton",
    "InetPtonA",
    "InetPtonW",
    "inet_ntop",
    "InetNtopA",
    "InetNtopW",
    "GetAddrInfoExA",
    "GetAddrInfoExW",
    "FreeAddrInfoEx",
    "FreeAddrInfoExW",
    "if_nametoindex",
    "if_indextoname",
    "ConvertInterfaceNameToLuidA",
    "ConvertInterfaceNameToLuidW",
    "ConvertInterfaceLuidToIndex",
    "RegLoadMUIStringA",
    "RegLoadMUIStringW",
    "RegDeleteTreeA",
    "RegDeleteTreeW",
    "RegGetValueA",
    "RegGetValueW",
    "SHGetKnownFolderPath",
    "SHCreateItemFromParsingName",
    # Win8+ symbols (superset of check_win7_abi.sh)
    "WaitOnAddress",
    "WakeByAddressSingle",
    "WakeByAddressAll",
    "GetSystemTimePreciseAsFileTime",
    "SetThreadDescription",
    "GetThreadDescription",
    "ProcessPrng",
    "CreateFile2",
    "CopyFile2",
    "GetCurrentThreadStackLimits",
    "PrefetchVirtualMemory",
    "DiscardVirtualMemory",
    "OfferVirtualMemory",
    "ReclaimVirtualMemory",
    "VirtualAlloc2",
    "MapViewOfFile3",
    "InitializeSynchronizationBarrier",
    "EnterSynchronizationBarrier",
    "DeleteSynchronizationBarrier",
    "SetProcessDpiAwarenessContext",
    "GetDpiForWindow",
    "GetDpiForSystem",
    "GetSystemMetricsForDpi",
    "AdjustWindowRectExForDpi",
}

# GetFileSizeEx was actually introduced in Windows XP (5.1) — keep it allowed.
FORBIDDEN_POST_XP_SYMBOLS.discard("GetFileSizeEx")


def rva_to_off(rva: int, sections: list[tuple[int, int, int, int]]) -> int | None:
    for vaddr, vsize, raw_off, raw_size in sections:
        span = max(vsize, raw_size)
        if vaddr <= rva < vaddr + span:
            off = raw_off + (rva - vaddr)
            return off if off < raw_off + raw_size else None
    return None


def read_cstr(data: bytes, off: int) -> str:
    end = data.find(b"\x00", off)
    if end < 0:
        end = len(data)
    return data[off:end].decode("ascii", errors="replace")


def parse_pe(path: Path):
    data = path.read_bytes()
    if len(data) < 0x40 or data[:2] != b"MZ":
        return None
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 > len(data) or data[pe_off:pe_off + 4] != b"PE\x00\x00":
        return None
    num_sec = struct.unpack_from("<H", data, pe_off + 6)[0]
    opt_size = struct.unpack_from("<H", data, pe_off + 20)[0]
    opt_off = pe_off + 24
    if opt_off + opt_size > len(data) or opt_size < 96:
        return None
    magic = struct.unpack_from("<H", data, opt_off)[0]
    if magic == 0x10B:  # PE32
        is_64 = False
        dd_off = opt_off + 96
    elif magic == 0x20B:  # PE32+
        is_64 = True
        dd_off = opt_off + 112
    else:
        return None

    os_major, os_minor = struct.unpack_from("<HH", data, opt_off + 40)
    sub_major, sub_minor = struct.unpack_from("<HH", data, opt_off + 48)
    sec_off = opt_off + opt_size
    sections = []
    for i in range(num_sec):
        so = sec_off + i * 40
        if so + 40 > len(data):
            break
        vsize, vaddr, raw_size, raw_off = struct.unpack_from("<IIII", data, so + 8)
        sections.append((vaddr, vsize, raw_off, raw_size))

    imports: dict[str, list[str]] = {}
    if dd_off + 16 <= opt_off + opt_size:
        imp_rva, _imp_size = struct.unpack_from("<II", data, dd_off + 8)
        if imp_rva:
            desc_off = rva_to_off(imp_rva, sections)
            while desc_off is not None and desc_off + 20 <= len(data):
                orig_ft, _ts, _fwd, name_rva, ft = struct.unpack_from("<IIIII", data, desc_off)
                if orig_ft == 0 and name_rva == 0 and ft == 0:
                    break
                name_off = rva_to_off(name_rva, sections)
                dll = read_cstr(data, name_off) if name_off is not None else "<unknown>"
                syms = imports.setdefault(dll, [])
                thunk_rva = orig_ft if orig_ft else ft
                thunk_off = rva_to_off(thunk_rva, sections) if thunk_rva else None
                step = 8 if is_64 else 4
                ord_mask = (1 << 63) if is_64 else (1 << 31)
                fmt = "<Q" if is_64 else "<I"
                while thunk_off is not None and thunk_off + step <= len(data):
                    val = struct.unpack_from(fmt, data, thunk_off)[0]
                    if val == 0:
                        break
                    if not (val & ord_mask):
                        hn_off = rva_to_off(val & 0x7FFFFFFF, sections)
                        if hn_off is not None and hn_off + 2 < len(data):
                            syms.append(read_cstr(data, hn_off + 2))
                    thunk_off += step
                desc_off += 20

    return (is_64, os_major, os_minor, sub_major, sub_minor, imports)


def is_forbidden_symbol(dll_lower: str, sym: str) -> bool:
    if dll_lower == "msvcrt.dll" and sym.endswith("_s"):
        return True
    if sym in FORBIDDEN_POST_XP_SYMBOLS:
        return True
    return sym.startswith(FORBIDDEN_POST_XP_PREFIXES)


def iter_files(args: list[str]):
    for arg in args:
        p = Path(arg)
        if p.is_file():
            yield p
        elif p.is_dir():
            for root, _dirs, files in os.walk(p, followlinks=True):
                for name in sorted(files):
                    fp = Path(root) / name
                    if fp.is_file():
                        yield fp
        else:
            print(f"check_winxp_abi: path not found: {arg}", file=sys.stderr)
            sys.exit(2)


checked = 0
fail = 0

for fp in iter_files(sys.argv[1:]):
    try:
        res = parse_pe(fp)
    except OSError:
        continue
    if res is None:
        continue
    checked += 1
    is_64, os_major, os_minor, sub_major, sub_minor, imports = res
    bad: list[str] = []

    if is_64:
        bad.append("expected PE32 (i386) for Windows XP, found PE32+ (x86_64)")
    if (os_major, os_minor) > (5, 1):
        bad.append(f"PE OS version {os_major}.{os_minor} > 5.1 (Windows XP)")
    if (sub_major, sub_minor) > (5, 1):
        bad.append(f"PE subsystem {sub_major}.{sub_minor} > 5.1 (Windows XP)")

    for dll, syms in sorted(imports.items()):
        dl = dll.lower()
        if dl.startswith(FORBIDDEN_DLL_PREFIXES) or dl in FORBIDDEN_DLLS:
            preview = ", ".join(syms[:6]) + (" ..." if len(syms) > 6 else "")
            bad.append(f"imports forbidden post-XP/dynamic DLL {dll} ({preview})")
        else:
            hits = sorted(s for s in syms if is_forbidden_symbol(dl, s))
            if hits:
                bad.append(f"imports post-XP symbol(s) from {dll}: {', '.join(hits)}")

    if bad:
        print(f"FAIL {fp}")
        for line in bad:
            print(f"       {line}")
        fail = 1
    else:
        print(f"ok   {fp} (os {os_major}.{os_minor}, subsys {sub_major}.{sub_minor}, {len(imports)} DLLs)")

if checked == 0:
    print(f"check_winxp_abi: no PE files in: {' '.join(sys.argv[1:])}", file=sys.stderr)
    sys.exit(1)

if fail == 0:
    print(f"check_winxp_abi: {checked} PE file(s) compatible with Windows XP SP3")
sys.exit(fail)
PY
