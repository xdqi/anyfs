#!/usr/bin/env python3
"""Unit tests for scripts/check_winxp_abi.sh using synthetic PE32 / PE32+ binaries."""

import os
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CHECKER = REPO_ROOT / "scripts" / "check_winxp_abi.sh"


def build_synthetic_pe(
    imports: dict[str, list[str]],
    *,
    is_64: bool = False,
    os_ver: tuple[int, int] = (5, 1),
    subsys_ver: tuple[int, int] = (5, 1),
) -> bytes:
    """Build a minimal valid PE32 or PE32+ image with one .idata section."""
    pe_off = 0x80
    sec_vaddr = 0x1000
    sec_raw_off = 0x200

    # Layout inside .idata (at RVA sec_vaddr):
    #   import descriptors (20 bytes each + 20-byte null terminator)
    #   OriginalFirstThunk arrays (4 or 8 bytes each + null terminator)
    #   DLL name C-strings
    #   IMAGE_IMPORT_BY_NAME entries (2-byte hint + ASCII name + NUL)
    dll_items = list(imports.items())
    ptr_size = 8 if is_64 else 4
    ptr_fmt = "<Q" if is_64 else "<I"

    desc_table_size = (len(dll_items) + 1) * 20
    cursor = desc_table_size

    thunk_offsets: list[int] = []
    for _dll, syms in dll_items:
        thunk_offsets.append(cursor)
        cursor += (len(syms) + 1) * ptr_size

    dll_name_offsets: list[int] = []
    dll_name_blobs: list[bytes] = []
    for dll, _syms in dll_items:
        dll_name_offsets.append(cursor)
        blob = dll.encode("ascii") + b"\x00"
        dll_name_blobs.append(blob)
        cursor += len(blob)

    hint_name_offsets: list[list[int]] = []
    hint_name_blobs: list[bytes] = []
    for _dll, syms in dll_items:
        per_dll: list[int] = []
        for sym in syms:
            if cursor % 2:
                hint_name_blobs.append(b"\x00")
                cursor += 1
            per_dll.append(cursor)
            blob = b"\x00\x00" + sym.encode("ascii") + b"\x00"
            hint_name_blobs.append(blob)
            cursor += len(blob)
        hint_name_offsets.append(per_dll)

    idata = bytearray()
    for i, (_dll, _syms) in enumerate(dll_items):
        oft_rva = sec_vaddr + thunk_offsets[i]
        name_rva = sec_vaddr + dll_name_offsets[i]
        idata += struct.pack("<IIIII", oft_rva, 0, 0, name_rva, oft_rva)
    idata += b"\x00" * 20

    for i, (_dll, _syms) in enumerate(dll_items):
        for hn_off in hint_name_offsets[i]:
            idata += struct.pack(ptr_fmt, sec_vaddr + hn_off)
        idata += struct.pack(ptr_fmt, 0)

    for blob in dll_name_blobs:
        idata += blob
    for blob in hint_name_blobs:
        idata += blob

    raw_size = ((len(idata) + 0x1FF) // 0x200) * 0x200
    if raw_size == 0:
        raw_size = 0x200
    idata_padded = bytes(idata).ljust(raw_size, b"\x00")

    opt_size = 240 if is_64 else 224
    magic = 0x20B if is_64 else 0x10B
    dd_rel = 112 if is_64 else 96

    opt = bytearray(opt_size)
    struct.pack_into("<H", opt, 0, magic)
    struct.pack_into("<HH", opt, 40, os_ver[0], os_ver[1])
    struct.pack_into("<HH", opt, 48, subsys_ver[0], subsys_ver[1])
    struct.pack_into("<H", opt, 68, 3)  # IMAGE_SUBSYSTEM_WINDOWS_CUI
    struct.pack_into("<I", opt, dd_rel - 4, 16)  # NumberOfRvaAndSizes
    if dll_items:
        struct.pack_into("<II", opt, dd_rel + 8, sec_vaddr, desc_table_size)

    dos = bytearray(pe_off)
    dos[0:2] = b"MZ"
    struct.pack_into("<I", dos, 0x3C, pe_off)

    coff = struct.pack(
        "<4sHHIIIHH",
        b"PE\x00\x00",
        0x8664 if is_64 else 0x014C,
        1,  # NumberOfSections
        0,
        0,
        0,
        opt_size,
        0x0102,
    )

    sec_hdr = struct.pack(
        "<8sIIIIIIHHI",
        b".idata\x00\x00",
        len(idata),
        sec_vaddr,
        raw_size,
        sec_raw_off,
        0,
        0,
        0,
        0,
        0xC0000040,
    )

    headers = bytes(dos) + coff + bytes(opt) + sec_hdr
    assert len(headers) <= sec_raw_off, f"headers too large: {len(headers)}"
    return headers.ljust(sec_raw_off, b"\x00") + idata_padded


class CheckWinXPAbiTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _run(self, filename: str, data: bytes) -> subprocess.CompletedProcess:
        p = self.tmp / filename
        p.write_bytes(data)
        return subprocess.run(
            [str(CHECKER), str(p)],
            capture_output=True,
            text=True,
        )

    def test_valid_xp_pe32_passes(self):
        pe = build_synthetic_pe(
            {
                "KERNEL32.dll": ["CreateFileW", "CloseHandle", "Sleep", "GetTickCount"],
                "msvcrt.dll": ["malloc", "free", "memcpy", "_snwprintf", "_ui64toa"],
                "ADVAPI32.dll": ["CryptAcquireContextA", "CryptGenRandom"],
            },
            os_ver=(5, 1),
            subsys_ver=(5, 1),
        )
        res = self._run("ok_xp.exe", pe)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_valid_nt4_msys_dll_passes(self):
        pe = build_synthetic_pe(
            {
                "KERNEL32.dll": ["VirtualProtect", "GetProcAddress"],
                "msvcrt.dll": ["malloc", "free"],
                "libwinpthread-1.dll": ["pthread_mutex_lock"],
            },
            os_ver=(4, 0),
            subsys_ver=(4, 0),
        )
        res = self._run("ok_nt4.dll", pe)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_rejects_pe32_plus_x64(self):
        pe = build_synthetic_pe({"KERNEL32.dll": ["Sleep"]}, is_64=True)
        res = self._run("bad_x64.dll", pe)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("PE32+", res.stdout + res.stderr)

    def test_rejects_vista_subsystem_version(self):
        pe = build_synthetic_pe({"KERNEL32.dll": ["Sleep"]}, subsys_ver=(6, 0))
        res = self._run("bad_subsys.exe", pe)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("6.0", res.stdout)

    def test_rejects_vista_os_version(self):
        pe = build_synthetic_pe({"KERNEL32.dll": ["Sleep"]}, os_ver=(6, 0))
        res = self._run("bad_osver.exe", pe)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("6.0", res.stdout)

    def test_rejects_forbidden_dlls(self):
        for dll in ("bcrypt.dll", "winwrap.dll", "ucrtbase.dll", "api-ms-win-crt-runtime-l1-1-0.dll"):
            with self.subTest(dll=dll):
                pe = build_synthetic_pe({dll: ["SomeFunc"]})
                res = self._run(f"bad_{dll}.dll", pe)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(dll, res.stdout)

    def test_rejects_msvcrt_secure_s_symbols(self):
        for sym in ("strtok_s", "_snwprintf_s", "_ui64toa_s", "strcpy_s"):
            with self.subTest(sym=sym):
                pe = build_synthetic_pe({"msvcrt.dll": ["malloc", sym]})
                res = self._run(f"bad_{sym}.dll", pe)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(sym, res.stdout)

    def test_rejects_post_xp_system_symbols(self):
        cases = [
            ("KERNEL32.dll", "AcquireSRWLockExclusive"),
            ("KERNEL32.dll", "InitializeConditionVariable"),
            ("KERNEL32.dll", "InitializeCriticalSectionEx"),
            ("KERNEL32.dll", "GetTickCount64"),
            ("KERNEL32.dll", "CreateThreadpoolWork"),
            ("KERNEL32.dll", "FlsAlloc"),
            ("KERNEL32.dll", "InitOnceExecuteOnce"),
            ("KERNEL32.dll", "WaitOnAddress"),
            ("KERNEL32.dll", "CancelIoEx"),
            ("KERNEL32.dll", "CompareStringEx"),
            ("WS2_32.dll", "WSAPoll"),
            ("WS2_32.dll", "inet_pton"),
            ("SHELL32.dll", "SHGetKnownFolderPath"),
            ("ADVAPI32.dll", "RegLoadMUIStringW"),
            ("IPHLPAPI.dll", "if_nametoindex"),
        ]
        for dll, sym in cases:
            with self.subTest(dll=dll, sym=sym):
                pe = build_synthetic_pe({dll: [sym]})
                res = self._run(f"bad_{sym}.dll", pe)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(sym, res.stdout)


if __name__ == "__main__":
    unittest.main()
