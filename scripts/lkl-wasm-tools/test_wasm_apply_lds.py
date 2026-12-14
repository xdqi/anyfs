#!/usr/bin/env python3
"""Unit and end-to-end tests for wasm_apply_lds.py."""

import os
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

TOOLS_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS_DIR))

import wasm_apply_lds as wal  # noqa: E402


# ── Minimal Wasm relocatable object builder for deterministic unit tests ──


def uleb(v: int) -> bytes:
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def sleb(v: int) -> bytes:
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0):
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def wstr(s: str) -> bytes:
    b = s.encode("utf-8")
    return uleb(len(b)) + b


def make_section(sec_id: int, body: bytes) -> bytes:
    return bytes([sec_id]) + uleb(len(body)) + body


def build_synthetic_wasm_obj(
    segments,
    symbols,
    data_relocs=None,
    code_relocs=None,
    include_datacount=False,
    extra_linking_subs=None,
):
    """Build a valid relocatable Wasm .o binary in memory.

    segments: list of (name, p2align, flags, data_bytes)
    symbols: list of dicts with keys:
      type (0=func, 1=data), flags, name, and for data: segment/offset/size
      (when not UNDEFINED); for func: index.
    data_relocs: list of (reloc_type, seg_idx, in_seg_off, sym_idx, addend_or_None)
    code_relocs: list of (reloc_type, code_off, sym_idx, addend_or_None)
    """
    data_relocs = data_relocs or []
    code_relocs = code_relocs or []
    extra_linking_subs = extra_linking_subs or []

    out = bytearray(b"\x00asm\x01\x00\x00\x00")
    sec_idx = 0

    # Section 0: TYPE (1 empty func type () -> ())
    type_body = uleb(1) + b"\x60\x00\x00"
    out += make_section(1, type_body)
    sec_idx += 1

    # Section 1: FUNCTION (1 func of type 0)
    func_body = uleb(1) + uleb(0)
    out += make_section(3, func_body)
    sec_idx += 1

    # Section 2: MEMORY (min 1 page)
    mem_body = uleb(1) + b"\x00" + uleb(1)
    out += make_section(5, mem_body)
    sec_idx += 1

    # Optional DATACOUNT (id=12) comes before CODE
    if include_datacount:
        out += make_section(12, uleb(len(segments)))
        sec_idx += 1

    # CODE section (1 trivial body with 16 nop bytes so code_relocs have room)
    code_sec_idx = sec_idx
    fbody = b"\x00" + b"\x01" * 16 + b"\x0b"
    code_body = uleb(1) + uleb(len(fbody)) + fbody
    out += make_section(10, code_body)
    sec_idx += 1

    # DATA section (id=11)
    data_sec_idx = sec_idx
    data_body = bytearray()
    data_body += uleb(len(segments))
    seg_payload_offsets = []
    cur_init_off = 0
    for name, p2align, flags, payload in segments:
        align = 1 << p2align
        cur_init_off = (cur_init_off + align - 1) & ~(align - 1)
        data_body += uleb(0)  # active, mem 0
        data_body += b"\x41" + sleb(cur_init_off) + b"\x0b"
        data_body += uleb(len(payload))
        seg_payload_offsets.append(len(data_body))
        data_body += payload
        cur_init_off += len(payload)
    out += make_section(11, bytes(data_body))
    sec_idx += 1

    # linking custom section
    link_body = bytearray()
    link_body += wstr("linking")
    link_body += uleb(2)  # version 2

    # SYMBOL_TABLE (subid=8)
    st = bytearray()
    st += uleb(len(symbols))
    for sym in symbols:
        st.append(sym["type"])
        st += uleb(sym["flags"])
        if sym["type"] == 0:
            st += uleb(sym["index"])
            if not (sym["flags"] & 0x10) or (sym["flags"] & 0x40):
                st += wstr(sym["name"])
        elif sym["type"] == 1:
            st += wstr(sym["name"])
            if not (sym["flags"] & 0x10):
                st += uleb(sym["segment"])
                st += uleb(sym["offset"])
                st += uleb(sym["size"])
        else:
            raise ValueError(sym["type"])
    link_body += bytes([8]) + uleb(len(st)) + st

    # SEGMENT_INFO (subid=5)
    si = bytearray()
    si += uleb(len(segments))
    for name, p2align, flags, _ in segments:
        si += wstr(name) + uleb(p2align) + uleb(flags)
    link_body += bytes([5]) + uleb(len(si)) + si

    # Extra unknown subsections (e.g. subid=9)
    for sub_id, sub_payload in extra_linking_subs:
        link_body += bytes([sub_id]) + uleb(len(sub_payload)) + sub_payload

    out += make_section(0, bytes(link_body))
    sec_idx += 1

    # reloc.CODE
    if code_relocs:
        rc = bytearray()
        rc += wstr("reloc.CODE")
        rc += uleb(code_sec_idx)
        rc += uleb(len(code_relocs))
        for rt, roff, sym_idx, addend in code_relocs:
            rc.append(rt)
            rc += uleb(roff)
            rc += uleb(sym_idx)
            if addend is not None:
                rc += sleb(addend)
        out += make_section(0, bytes(rc))
        sec_idx += 1

    # reloc.DATA
    if data_relocs:
        rd = bytearray()
        rd += wstr("reloc.DATA")
        rd += uleb(data_sec_idx)
        rd += uleb(len(data_relocs))
        resolved = []
        for rt, sidx, in_seg_off, sym_idx, addend in data_relocs:
            resolved.append((seg_payload_offsets[sidx] + in_seg_off, rt, sym_idx, addend))
        resolved.sort(key=lambda x: x[0])
        for roff, rt, sym_idx, addend in resolved:
            rd.append(rt)
            rd += uleb(roff)
            rd += uleb(sym_idx)
            if addend is not None:
                rd += sleb(addend)
        out += make_section(0, bytes(rd))
        sec_idx += 1

    return bytes(out)


class TestParseLds(unittest.TestCase):
    def test_parses_aliases_sections_align_keep_sort_discard(self):
        lds = """
        jiffies = jiffies_64;
        SECTIONS
        {
          .text : { _stext = .; *(.text) _etext = .; }
          __init_begin = .;
          .init.data : AT(ADDR(.init.data) - 0) {
            KEEP(*(SORT(___kentry+*)))
            . = ALIGN((1 << 3));
            __initcall4_start = .;
            KEEP(*(.initcall4.init))
            KEEP(*(.initcall4s.init))
            __initcall5_start = .;
            KEEP(*(.initcall5.init))
            KEEP(*(.initcallrootfs.init))
            __initcall6_start = .;
          }
          __init_end = .;
          /DISCARD/ : { *(.modinfo) *(.exitcall.exit) }
        }
        """
        script = wal.parse_lds(lds)
        self.assertEqual(script.aliases, {"jiffies": "jiffies_64"})
        out_names = [
            item.name
            for item in script.items
            if isinstance(item, wal.LdsOutputSection)
        ]
        self.assertEqual(out_names, [".text", ".init.data", "/DISCARD/"])

    def test_parses_real_vmlinux_lds_if_present(self):
        real_lds = TOOLS_DIR.parent.parent / "lkl-wasm/arch/lkl/kernel/vmlinux.lds"
        if not real_lds.exists():
            self.skipTest("lkl-wasm/arch/lkl/kernel/vmlinux.lds not present")
        script = wal.parse_lds(real_lds.read_text())
        self.assertEqual(script.aliases.get("jiffies"), "jiffies_64")
        # Verify key output sections are parsed
        out_names = [
            item.name
            for item in script.items
            if isinstance(item, wal.LdsOutputSection)
        ]
        for expected in (".text", ".init.data", ".rodata", ".pci_fixup", "__param", ".data", "/DISCARD/"):
            self.assertIn(expected, out_names)


class TestApplyLdsSynthetic(unittest.TestCase):
    def test_merges_initcalls_contiguously_remaps_relocs_discards_and_aliases(self):
        lds = """
        jiffies = jiffies_64;
        SECTIONS
        {
          .text : { _stext = .; _etext = .; }
          __init_begin = .;
          .init.data : AT(ADDR(.init.data) - 0) {
            *(.init.data)
            . = ALIGN(8);
            __initcall4_start = .;
            KEEP(*(.initcall4.init))
            KEEP(*(.initcall4s.init))
            __initcall5_start = .;
            KEEP(*(.initcall5.init))
            KEEP(*(.initcallrootfs.init))
            __initcall6_start = .;
          }
          __init_end = .;
          .notes : { __start_notes = .; KEEP(*(.note.*)) __stop_notes = .; }
          .notes : { __start_notes = .; KEEP(*(.note.*)) __stop_notes = .; }
          . = ALIGN(16);
          __ex_table : { __start___ex_table = .; KEEP(*(__ex_table)) __stop___ex_table = .; }
          /DISCARD/ : { *(.modinfo) *(.exitcall.exit) }
        }
        """
        # Deliberately put segments in scrambled order!
        segments = [
            (".modinfo", 0, 0, b"license=GPL\x00"),                        # 0 -> discard
            (".initcallrootfs.init", 2, 0, b"\x04\x00\x00\x00"),            # 1 -> .init.data
            (".data.jiffies_64", 3, 0, b"\x00" * 8),                        # 2 -> unmatched (kept)
            (".init.data", 0, 0, b"\xaa\xbb\xcc"),                          # 3 -> .init.data (3 bytes, tests ALIGN(8)!)
            (".initcall4s.init", 2, 0, b"\x02\x00\x00\x00"),                # 4 -> .init.data
            (".exitcall.exit", 2, 0, b"\x99\x00\x00\x00"),                  # 5 -> discard (with reloc!)
            (".initcall4.init", 2, 0, b"\x01\x00\x00\x00"),                 # 6 -> .init.data
            (".initcall5.init", 2, 0, b"\x03\x00\x00\x00"),                 # 7 -> .init.data
            (".note.Linux", 2, 0, b"NOTE1234"),                             # 8 -> .notes (first block)
            (".bss.counter", 2, 0, b"\x00\x00\x00\x00"),                    # 9 -> unmatched (kept)
        ]
        symbols = [
            {"type": 0, "flags": 0, "index": 0, "name": "fn0"},                                  # 0
            {"type": 1, "flags": 0, "name": "jiffies_64", "segment": 2, "offset": 0, "size": 8}, # 1
            {"type": 1, "flags": 0x10, "name": "jiffies"},                                       # 2
            {"type": 1, "flags": 0x10, "name": "__initcall4_start"},                             # 3
            {"type": 1, "flags": 0x10, "name": "__initcall5_start"},                             # 4
            {"type": 1, "flags": 0x10, "name": "__initcall6_start"},                             # 5
            {"type": 1, "flags": 0x10, "name": "__init_begin"},                                  # 6
            {"type": 1, "flags": 0x10, "name": "__init_end"},                                    # 7
            {"type": 1, "flags": 0x10, "name": "_stext"},                                        # 8
            {"type": 1, "flags": 0x10, "name": "_etext"},                                        # 9
            {"type": 1, "flags": 0x10, "name": "__start_notes"},                                 # 10
            {"type": 1, "flags": 0x10, "name": "__stop_notes"},                                  # 11
            {"type": 1, "flags": 0x10, "name": "__start___ex_table"},                            # 12
            {"type": 1, "flags": 0x10, "name": "__stop___ex_table"},                             # 13
            {"type": 1, "flags": 0x02, "name": "modinfo_sym", "segment": 0, "offset": 0, "size": 12}, # 14 (discarded)
            {"type": 1, "flags": 0x02, "name": "modinfo_sym", "segment": 0, "offset": 0, "size": 12}, # 15 (duplicate local in discarded!)
            {"type": 1, "flags": 0x02, "name": "exit_sym", "segment": 5, "offset": 0, "size": 4},     # 16 (discarded)
            {"type": 1, "flags": 0, "name": "init_var", "segment": 3, "offset": 1, "size": 2},        # 17
            {"type": 1, "flags": 0, "name": "ic_rootfs", "segment": 1, "offset": 0, "size": 4},       # 18
            {"type": 1, "flags": 0, "name": "counter", "segment": 9, "offset": 0, "size": 4},         # 19
        ]
        # Relocs: table index relocs in initcalls + exitcall, plus memory addr reloc in .data.jiffies_64
        data_relocs = [
            (2, 1, 0, 0, None),   # .initcallrootfs.init -> fn0
            (2, 4, 0, 0, None),   # .initcall4s.init -> fn0
            (2, 5, 0, 0, None),   # .exitcall.exit -> fn0 (MUST BE DROPPED)
            (2, 6, 0, 0, None),   # .initcall4.init -> fn0
            (2, 7, 0, 0, None),   # .initcall5.init -> fn0
            (5, 2, 0, 19, 4),     # .data.jiffies_64 -> counter + 4
        ]
        raw = build_synthetic_wasm_obj(
            segments,
            symbols,
            data_relocs=data_relocs,
            include_datacount=True,
            extra_linking_subs=[(9, b"\xde\xad\xbe\xef")],
        )

        out = wal.apply_lds_bytes(raw, wal.parse_lds(lds))
        parsed = wal.parse_wasm_object(out)

        # Expect 4 output segments: .init.data, .notes, .data.jiffies_64, .bss.counter
        seg_names = [s.name for s in parsed.segments]
        self.assertEqual(seg_names, [".init.data", ".notes", ".data.jiffies_64", ".bss.counter"])

        # DATACOUNT updated to 4
        self.assertEqual(parsed.datacount, 4)

        # Unknown linking subsection (subid=9) preserved verbatim
        extra = [s for s in parsed.extra_linking_subs if s[0] == 9]
        self.assertEqual(extra, [(9, b"\xde\xad\xbe\xef")])

        # .init.data payload: 3 bytes (\xaa\xbb\xcc) + 5 bytes zero pad to ALIGN(8) + 4*4 bytes (4, 4s, 5, rootfs)
        init_seg = parsed.segments[0]
        self.assertEqual(
            init_seg.data,
            b"\xaa\xbb\xcc" + b"\x00" * 5
            + b"\x01\x00\x00\x00"
            + b"\x02\x00\x00\x00"
            + b"\x03\x00\x00\x00"
            + b"\x04\x00\x00\x00",
        )
        # KEEP(...) sets WASM_SEG_FLAG_RETAIN (0x4) and p2align >= 3 (from ALIGN(8))
        self.assertTrue(init_seg.flags & wal.WASM_SEG_FLAG_RETAIN)
        self.assertGreaterEqual(init_seg.p2align, 3)

        # Symbol table preserves exact count and indices, zero WASM_SYM_ABSOLUTE
        self.assertEqual(len(parsed.symbols), len(symbols))
        by_name = {s.name: s for s in parsed.symbols if s.name}
        for sym in parsed.symbols:
            self.assertFalse(sym.flags & wal.WASM_SYM_ABSOLUTE, f"{sym.name} is still ABSOLUTE")

        # Check exact bracket offsets on .init.data (seg 0)
        self.assertEqual((by_name["__init_begin"].segment, by_name["__init_begin"].offset), (0, 0))
        self.assertEqual((by_name["__initcall4_start"].segment, by_name["__initcall4_start"].offset), (0, 8))
        self.assertEqual((by_name["__initcall5_start"].segment, by_name["__initcall5_start"].offset), (0, 16))
        self.assertEqual((by_name["__initcall6_start"].segment, by_name["__initcall6_start"].offset), (0, 24))
        self.assertEqual((by_name["__init_end"].segment, by_name["__init_end"].offset), (0, 24))

        # Defined symbol inside merged segment remapped cleanly
        self.assertEqual((by_name["init_var"].segment, by_name["init_var"].offset), (0, 1))
        self.assertEqual((by_name["ic_rootfs"].segment, by_name["ic_rootfs"].offset), (0, 20))

        # Duplicate .notes preserves first matching block (8 bytes on seg 1)
        self.assertEqual((by_name["__start_notes"].segment, by_name["__start_notes"].offset), (1, 0))
        self.assertEqual((by_name["__stop_notes"].segment, by_name["__stop_notes"].offset), (1, 8))

        # Empty ranges: both start and stop bind to identical (segment, offset)
        self.assertEqual(
            (by_name["_stext"].segment, by_name["_stext"].offset),
            (by_name["_etext"].segment, by_name["_etext"].offset),
        )
        self.assertEqual(
            (by_name["__start___ex_table"].segment, by_name["__start___ex_table"].offset),
            (by_name["__stop___ex_table"].segment, by_name["__stop___ex_table"].offset),
        )

        # Alias jiffies -> jiffies_64 (on unmatched seg 2)
        self.assertEqual(by_name["jiffies_64"].segment, 2)
        self.assertEqual((by_name["jiffies"].segment, by_name["jiffies"].offset), (2, 0))
        self.assertFalse(by_name["jiffies"].flags & wal.WASM_SYM_UNDEFINED)

        # Discarded symbols converted to uniquely-named WEAK UNDEFINED (never LOCAL UNDEFINED, no duplicate names)
        discarded_names = set()
        for idx in (14, 15, 16):
            ds = parsed.symbols[idx]
            self.assertTrue(ds.flags & wal.WASM_SYM_UNDEFINED)
            self.assertTrue(ds.flags & wal.WASM_SYM_BINDING_WEAK)
            self.assertFalse(ds.flags & wal.WASM_SYM_BINDING_LOCAL)
            self.assertNotIn(ds.name, discarded_names)
            discarded_names.add(ds.name)

        # reloc.DATA: 5 kept relocs (exitcall dropped), strictly sorted by offset!
        self.assertEqual(len(parsed.data_relocs), 5)
        offsets = [r.offset for r in parsed.data_relocs]
        self.assertEqual(offsets, sorted(offsets))
        # First 4 relocs in .init.data at offsets +8, +12, +16, +20 from seg0 payload start
        seg0_start = parsed.segments[0].payload_off_in_section
        self.assertEqual(offsets[:4], [seg0_start + 8, seg0_start + 12, seg0_start + 16, seg0_start + 20])
        # 5th reloc in .data.jiffies_64 with addend 4
        seg2_start = parsed.segments[2].payload_off_in_section
        self.assertEqual(parsed.data_relocs[4].offset, seg2_start)
        self.assertEqual(parsed.data_relocs[4].sym_index, 19)
        self.assertEqual(parsed.data_relocs[4].addend, 4)

    def test_sort_pattern_orders_segments_lexicographically(self):
        lds = """
        SECTIONS {
          .kentry : { __start = .; KEEP(*(SORT(___kentry+*))) __stop = .; }
        }
        """
        segments = [
            ("___kentry+z", 0, 0, b"Z"),
            ("___kentry+a", 0, 0, b"A"),
            ("___kentry+m", 0, 0, b"M"),
        ]
        symbols = [
            {"type": 1, "flags": 0x10, "name": "__start"},
            {"type": 1, "flags": 0x10, "name": "__stop"},
        ]
        raw = build_synthetic_wasm_obj(segments, symbols)
        out = wal.apply_lds_bytes(raw, wal.parse_lds(lds))
        parsed = wal.parse_wasm_object(out)
        self.assertEqual(len(parsed.segments), 1)
        self.assertEqual(parsed.segments[0].data, b"AMZ")

    def test_rejects_live_reference_to_discarded_symbol(self):
        lds = """
        SECTIONS {
          .data : { *(.data) }
          /DISCARD/ : { *(.modinfo) }
        }
        """
        segments = [
            (".modinfo", 0, 0, b"abc\x00"),
            (".data", 2, 0, b"\x00\x00\x00\x00"),
        ]
        symbols = [
            {"type": 1, "flags": 0, "name": "discarded_sym", "segment": 0, "offset": 0, "size": 4},
        ]
        # Non-discarded .data has a relocation referencing discarded_sym!
        data_relocs = [(5, 1, 0, 0, 0)]
        raw = build_synthetic_wasm_obj(segments, symbols, data_relocs=data_relocs)
        with self.assertRaises(ValueError):
            wal.apply_lds_bytes(raw, wal.parse_lds(lds))


class TestEndToEndEmccNode(unittest.TestCase):
    """Compile real C with emcc, partial-link with stock wasm-ld -r, run
    wasm_apply_lds.py, final-link with emcc -Wl,--gc-sections, execute in node."""

    def test_real_emcc_gc_sections_preserves_intermediate_initcalls_and_jiffies(self):
        emsdk = pathlib.Path(os.environ.get("EMSDK", pathlib.Path.home() / "emsdk"))
        emcc = emsdk / "upstream/emscripten/emcc"
        wasm_ld = emsdk / "upstream/bin/wasm-ld"
        node = shutil.which("node")
        if not (emcc.is_file() and wasm_ld.is_file() and node):
            self.skipTest("emsdk or node not available")

        with tempfile.TemporaryDirectory() as td:
            t = pathlib.Path(td)
            (t / "vmlinux.lds").write_text(
                """
                jiffies = jiffies_64;
                SECTIONS {
                  .init.data : AT(ADDR(.init.data) - 0) {
                    . = ALIGN(8);
                    __initcall4_start = .;
                    KEEP(*(.initcall4.init))
                    KEEP(*(.initcall4s.init))
                    __initcall5_start = .;
                    KEEP(*(.initcall5.init))
                    KEEP(*(.initcall5s.init))
                    __initcallrootfs_start = .;
                    KEEP(*(.initcallrootfs.init))
                    __initcall6_start = .;
                  }
                  __ex_table : { __start___ex_table = .; KEEP(*(__ex_table)) __stop___ex_table = .; }
                  /DISCARD/ : { *(.modinfo) *(.exitcall.exit) }
                }
                """
            )
            (t / "calls.c").write_text(
                """
                #include <stdint.h>
                #include <stdio.h>
                typedef int (*initcall_t)(void);
                static int ic4(void) { puts("ic4"); return 0; }
                static int ic4s(void) { puts("ic4s"); return 0; }
                static int ic5(void) { puts("ic5"); return 0; }
                static int ic5s(void) { puts("ic5s"); return 0; }
                static int ic_rootfs(void) { puts("default_rootfs"); return 0; }
                static int ic_exit(void) { puts("SHOULD_NOT_RUN"); return 0; }

                __attribute__((used, section(".initcall4.init"))) static initcall_t p4 = ic4;
                __attribute__((used, section(".initcall4s.init"))) static initcall_t p4s = ic4s;
                __attribute__((used, section(".initcall5.init"))) static initcall_t p5 = ic5;
                __attribute__((used, section(".initcall5s.init"))) static initcall_t p5s = ic5s;
                __attribute__((used, section(".initcallrootfs.init"))) static initcall_t pr = ic_rootfs;
                __attribute__((used, section(".exitcall.exit"))) static initcall_t px = ic_exit;
                __attribute__((used, section(".modinfo"))) static const char mi[] = "license=GPL";

                volatile uint64_t jiffies_64 = 0x1122334455667788ULL;
                """
            )
            (t / "main.c").write_text(
                """
                #include <stdint.h>
                #include <stdio.h>
                typedef int (*initcall_t)(void);
                extern initcall_t __initcall4_start[], __initcall5_start[], __initcall6_start[];
                extern char __start___ex_table[], __stop___ex_table[];
                extern volatile uint64_t jiffies_64;
                extern volatile uint32_t jiffies;

                int main(void) {
                    for (initcall_t *fn = __initcall4_start; fn < __initcall5_start; fn++) (*fn)();
                    for (initcall_t *fn = __initcall5_start; fn < __initcall6_start; fn++) (*fn)();
                    if ((uintptr_t)__start___ex_table != (uintptr_t)__stop___ex_table) return 10;
                    if (jiffies != 0x55667788U) return 11;
                    jiffies_64 = 0xaabbccdd12345678ULL;
                    if (jiffies != 0x12345678U) return 12;
                    puts("OK");
                    return 0;
                }
                """
            )
            subprocess.run([str(emcc), "-O2", "-c", str(t / "calls.c"), "-o", str(t / "calls.o")], check=True)
            subprocess.run([str(emcc), "-O2", "-c", str(t / "main.c"), "-o", str(t / "main.o")], check=True)
            subprocess.run([str(wasm_ld), "-r", str(t / "calls.o"), str(t / "main.o"), "-o", str(t / "merged.o")], check=True)

            wal.apply_lds_file(str(t / "merged.o"), str(t / "vmlinux.lds"), str(t / "linked.o"))

            # Final link with --gc-sections (default in emcc)
            subprocess.run(
                [str(emcc), "-O2", "-Wl,--gc-sections", str(t / "linked.o"), "-o", str(t / "prog.js")],
                check=True,
            )
            res = subprocess.run([node, str(t / "prog.js")], capture_output=True, text=True, check=True)
            self.assertEqual(
                res.stdout.strip().splitlines(),
                ["ic4", "ic4s", "ic5", "ic5s", "default_rootfs", "OK"],
            )


if __name__ == "__main__":
    unittest.main()
