#!/usr/bin/env python3
"""Apply a GNU-ld SECTIONS{} linker script (arch/lkl/kernel/vmlinux.lds)
to a stock relocatable WebAssembly object produced by `wasm-ld -r`.

Why this exists:
  Upstream LLVM wasm-ld does not implement GNU-ld `--script` / `SECTIONS{}`.
  Previously we depended on a forked LLVM 18 wasm-ld (`xdqi/llvm-wasm`) plus
  `wasm_fix_absolute_brackets.py` to convert the fork's WASM_SYM_ABSOLUTE
  bracket symbols back to segment-relative symbols. That fork also split each
  input-section clause into a separate DATA segment and dropped LLVM 19+
  WASM_SEG_FLAG_RETAIN, allowing `emcc --gc-sections` to silently discard
  unreferenced intermediate initcall segments (such as `.initcallrootfs.init`).

What this script does:
  1. Parses `vmlinux.lds` (top-level aliases like `jiffies = jiffies_64;`,
     `SECTIONS{}`, output sections, `KEEP(...)`, `SORT(...)`, `. = ALIGN(...)`,
     `sym = .;`, and `/DISCARD/`).
  2. Merges all input DATA segments matched by each output section into a
     SINGLE contiguous DATA segment in exact linker-script order, preserving
     internal alignment and marking `KEEP(...)` output sections with
     `WASM_SEG_FLAG_RETAIN`.
  3. Discards input segments matched by `/DISCARD/`, drops their `reloc.DATA`
     entries, and converts unreferenced symbols defined in discarded segments
     to `WASM_SYM_UNDEFINED | WASM_SYM_BINDING_WEAK` (preserving every symbol
     index 0..N-1 so `CODE` and `reloc.CODE` require zero edits).
  4. Keeps unmatched input DATA segments (e.g. `-fdata-sections` `.data.*` and
     `.bss.*`) intact so final-link `--gc-sections` can still prune unused data.
  5. Rewrites `DATA`, `DATACOUNT` (if present), `linking` (`SEGMENT_INFO`,
     `SYMBOL_TABLE`, `COMDAT_INFO`, preserving any unknown subsections), and
     `reloc.DATA` (remapped and sorted ascending by new offset).
  6. Resolves every linker-script bracket symbol and alias to an exact
     segment-relative DATA symbol (zero `WASM_SYM_ABSOLUTE` symbols).

Usage:
  wasm_apply_lds.py --lds <vmlinux.lds> <in.o> [out.o]
"""

from __future__ import annotations

import argparse
import bisect
import dataclasses
import fnmatch
import pathlib
import re
import sys
from typing import Dict, List, Optional, Sequence, Tuple

# ── Wasm binary format constants ────────────────────────────────────────

SEC_CUSTOM = 0
SEC_CODE = 10
SEC_DATA = 11
SEC_DATACOUNT = 12

WASM_SYMBOL_TYPE_FUNCTION = 0
WASM_SYMBOL_TYPE_DATA = 1
WASM_SYMBOL_TYPE_GLOBAL = 2
WASM_SYMBOL_TYPE_SECTION = 3
WASM_SYMBOL_TYPE_EVENT = 4
WASM_SYMBOL_TYPE_TABLE = 5

WASM_SYM_BINDING_WEAK = 0x01
WASM_SYM_BINDING_LOCAL = 0x02
WASM_SYM_VISIBILITY_HIDDEN = 0x04
WASM_SYM_UNDEFINED = 0x10
WASM_SYM_EXPORTED = 0x20
WASM_SYM_EXPLICIT_NAME = 0x40
WASM_SYM_NO_STRIP = 0x80
WASM_SYM_TLS = 0x100
WASM_SYM_ABSOLUTE = 0x200

WASM_SEGMENT_INFO = 5
WASM_INIT_FUNCS = 6
WASM_COMDAT_INFO = 7
WASM_SYMBOL_TABLE = 8

WASM_COMDAT_DATA = 0

WASM_SEG_FLAG_STRINGS = 0x01
WASM_SEG_FLAG_TLS = 0x02
WASM_SEG_FLAG_RETAIN = 0x04

WASM_NAMES_DATA_SEGMENT = 9

# Exact set of LLVM 24 R_WASM_* relocation types carrying a signed SLEB addend.
RELOC_HAS_ADDEND = frozenset({
    3,   # R_WASM_MEMORY_ADDR_LEB
    4,   # R_WASM_MEMORY_ADDR_SLEB
    5,   # R_WASM_MEMORY_ADDR_I32
    8,   # R_WASM_FUNCTION_OFFSET_I32
    9,   # R_WASM_SECTION_OFFSET_I32
    11,  # R_WASM_MEMORY_ADDR_REL_SLEB
    14,  # R_WASM_MEMORY_ADDR_LEB64
    15,  # R_WASM_MEMORY_ADDR_SLEB64
    16,  # R_WASM_MEMORY_ADDR_I64
    17,  # R_WASM_MEMORY_ADDR_REL_SLEB64
    21,  # R_WASM_MEMORY_ADDR_TLS_SLEB
    22,  # R_WASM_FUNCTION_OFFSET_I64
    23,  # R_WASM_MEMORY_ADDR_LOCREL_I32
    25,  # R_WASM_MEMORY_ADDR_TLS_SLEB64
    27,  # R_WASM_MEMORY_ADDR_LOCREL_I64
})


# ── LEB128 & string helpers ─────────────────────────────────────────────


def read_uleb(buf: bytes | bytearray, off: int) -> Tuple[int, int]:
    r = 0
    shift = 0
    while True:
        b = buf[off]
        off += 1
        r |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return r, off
        shift += 7


def read_sleb(buf: bytes | bytearray, off: int) -> Tuple[int, int]:
    r = 0
    shift = 0
    while True:
        b = buf[off]
        off += 1
        r |= (b & 0x7F) << shift
        shift += 7
        if (b & 0x80) == 0:
            if b & 0x40:
                r |= -(1 << shift)
            return r, off


def write_uleb(v: int) -> bytes:
    if v < 0:
        raise ValueError(f"negative value for ULEB128: {v}")
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def write_sleb(v: int) -> bytes:
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0):
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def read_string(buf: bytes | bytearray, off: int) -> Tuple[str, int]:
    n, off = read_uleb(buf, off)
    return bytes(buf[off : off + n]).decode("utf-8"), off + n


def write_string(s: str) -> bytes:
    b = s.encode("utf-8")
    return write_uleb(len(b)) + b


# ── Linker script AST & parser ──────────────────────────────────────────


@dataclasses.dataclass
class LdsAlign:
    align: int


@dataclasses.dataclass
class LdsSymAssign:
    name: str


@dataclasses.dataclass
class LdsInputSpec:
    patterns: List[str]
    keep: bool = False
    sort_by_name: bool = False


@dataclasses.dataclass
class LdsOutputSection:
    name: str
    body: List[object]  # LdsAlign | LdsSymAssign | LdsInputSpec


@dataclasses.dataclass
class LdsScript:
    aliases: Dict[str, str]
    items: List[object]  # LdsAlign | LdsSymAssign | LdsOutputSection


_LDS_TOKEN_RE = re.compile(
    r"""
    /\*.*?\*/             | # C block comment
    //[^\n]*              | # C++ line comment
    <<|>>                 | # shift ops
    [{}();:,=]            | # single-char punctuation
    \s+                   | # whitespace
    [^\s{}();:,=]+          # word / glob / number / operator
    """,
    re.VERBOSE | re.DOTALL,
)


def _tokenize_lds(text: str) -> List[str]:
    tokens: List[str] = []
    for m in _LDS_TOKEN_RE.finditer(text):
        tok = m.group(0)
        if tok[0].isspace() or tok.startswith("/*") or tok.startswith("//"):
            continue
        tokens.append(tok)
    return tokens


_EXPR_TOKEN_RE = re.compile(r"0[xX][0-9a-fA-F]+|\d+|<<|>>|[()+\-*/&|]")


def _eval_const_expr(expr_tokens: Sequence[str]) -> int:
    """Safely evaluate integer arithmetic expressions in ALIGN(...)."""
    flat: List[str] = []
    for t in expr_tokens:
        pos = 0
        while pos < len(t):
            m = _EXPR_TOKEN_RE.match(t, pos)
            if not m:
                raise ValueError(f"unsupported token {t!r} in ALIGN expression")
            flat.append(m.group(0))
            pos = m.end()

    idx = 0

    def peek() -> Optional[str]:
        return flat[idx] if idx < len(flat) else None

    def eat(expected: Optional[str] = None) -> str:
        nonlocal idx
        if idx >= len(flat):
            raise ValueError("unexpected end of ALIGN expression")
        tok = flat[idx]
        if expected is not None and tok != expected:
            raise ValueError(f"expected {expected!r}, got {tok!r}")
        idx += 1
        return tok

    def parse_bitor() -> int:
        v = parse_bitand()
        while peek() == "|":
            eat("|")
            v |= parse_bitand()
        return v

    def parse_bitand() -> int:
        v = parse_shift()
        while peek() == "&":
            eat("&")
            v &= parse_shift()
        return v

    def parse_shift() -> int:
        v = parse_add()
        while peek() in ("<<", ">>"):
            op = eat()
            rhs = parse_add()
            v = (v << rhs) if op == "<<" else (v >> rhs)
        return v

    def parse_add() -> int:
        v = parse_mul()
        while peek() in ("+", "-"):
            op = eat()
            rhs = parse_mul()
            v = (v + rhs) if op == "+" else (v - rhs)
        return v

    def parse_mul() -> int:
        v = parse_unary()
        while peek() in ("*", "/"):
            op = eat()
            rhs = parse_unary()
            v = (v * rhs) if op == "*" else (v // rhs)
        return v

    def parse_unary() -> int:
        if peek() == "+":
            eat("+")
            return parse_unary()
        if peek() == "-":
            eat("-")
            return -parse_unary()
        if peek() == "(":
            eat("(")
            v = parse_bitor()
            eat(")")
            return v
        tok = eat()
        return int(tok, 0)

    val = parse_bitor()
    if idx != len(flat):
        raise ValueError(f"trailing tokens in ALIGN expression: {flat[idx:]}")
    return val


def parse_lds(text: str) -> LdsScript:
    tokens = _tokenize_lds(text)
    pos = 0
    n = len(tokens)

    def peek(offset: int = 0) -> Optional[str]:
        i = pos + offset
        return tokens[i] if i < n else None

    def eat(expected: Optional[str] = None) -> str:
        nonlocal pos
        if pos >= n:
            raise ValueError(f"unexpected EOF (expected {expected!r})")
        tok = tokens[pos]
        if expected is not None and tok != expected:
            raise ValueError(f"expected {expected!r}, got {tok!r} near {tokens[max(0, pos-3):pos+4]}")
        pos += 1
        return tok

    def read_balanced_parens() -> List[str]:
        eat("(")
        depth = 1
        inner: List[str] = []
        while depth > 0:
            tok = eat()
            if tok == "(":
                depth += 1
                inner.append(tok)
            elif tok == ")":
                depth -= 1
                if depth > 0:
                    inner.append(tok)
            else:
                inner.append(tok)
        return inner

    def parse_align_stmt() -> LdsAlign:
        # Caller checked `. = ALIGN(...)`
        eat(".")
        eat("=")
        eat("ALIGN")
        expr = read_balanced_parens()
        if peek() == ";":
            eat(";")
        return LdsAlign(_eval_const_expr(expr))

    def parse_input_clause(keep: bool) -> List[LdsInputSpec]:
        # Parses `*( ... )` (or `KEEP( *( ... ) )`)
        eat("*")
        eat("(")
        specs: List[LdsInputSpec] = []
        plain: List[str] = []

        def flush_plain() -> None:
            if plain:
                specs.append(LdsInputSpec(list(plain), keep=keep, sort_by_name=False))
                plain.clear()

        while peek() != ")":
            tok = peek()
            if tok in ("SORT", "SORT_BY_NAME", "SORT_BY_INIT_PRIORITY", "SORT_BY_ALIGNMENT"):
                flush_plain()
                eat()
                inner = read_balanced_parens()
                # Flatten any nested SORT(...)
                pats = [t for t in inner if t not in ("SORT", "SORT_BY_NAME", "(", ")")]
                if pats:
                    specs.append(LdsInputSpec(pats, keep=keep, sort_by_name=True))
            elif tok == "EXCLUDE_FILE":
                eat()
                read_balanced_parens()
            else:
                plain.append(eat())
        eat(")")
        flush_plain()
        return specs

    def parse_section_body() -> List[object]:
        eat("{")
        body: List[object] = []
        while peek() != "}":
            tok = peek()
            if tok == ";":
                eat(";")
            elif tok == "." and peek(1) == "=" and peek(2) == "ALIGN":
                body.append(parse_align_stmt())
            elif tok == "." and peek(1) == "=":
                # Skip other `. = ...;` assignments
                while peek() not in (";", "}", None):
                    eat()
                if peek() == ";":
                    eat(";")
            elif tok == "KEEP":
                eat("KEEP")
                eat("(")
                if peek() == "*":
                    body.extend(parse_input_clause(keep=True))
                else:
                    # Skip unexpected KEEP content up to matching ')'
                    depth = 1
                    while depth > 0:
                        t = eat()
                        if t == "(":
                            depth += 1
                        elif t == ")":
                            depth -= 1
                    continue
                eat(")")
            elif tok == "*":
                body.extend(parse_input_clause(keep=False))
            elif tok in ("PROVIDE", "PROVIDE_HIDDEN"):
                eat()
                inner = read_balanced_parens()
                if peek() == ";":
                    eat(";")
                if len(inner) >= 3 and inner[1] == "=" and inner[2] == ".":
                    body.append(LdsSymAssign(inner[0]))
            elif tok == "CONSTRUCTORS":
                eat("CONSTRUCTORS")
                if peek() == ";":
                    eat(";")
            elif peek(1) == "=":
                sym_name = eat()
                eat("=")
                rhs = []
                while peek() not in (";", "}", None):
                    rhs.append(eat())
                if peek() == ";":
                    eat(";")
                if rhs == ["."]:
                    body.append(LdsSymAssign(sym_name))
            else:
                raise ValueError(
                    f"unexpected token {tok!r} in section body near {tokens[max(0, pos-3):pos+5]}"
                )
        eat("}")
        return body

    aliases: Dict[str, str] = {}
    items: List[object] = []

    while pos < n:
        tok = peek()
        if tok == "SECTIONS":
            eat("SECTIONS")
            eat("{")
            while peek() != "}":
                t = peek()
                if t == ";":
                    eat(";")
                elif t == "." and peek(1) == "=" and peek(2) == "ALIGN":
                    items.append(parse_align_stmt())
                elif t == "." and peek(1) == "=":
                    while peek() not in (";", "}", None):
                        eat()
                    if peek() == ";":
                        eat(";")
                elif t in ("PROVIDE", "PROVIDE_HIDDEN"):
                    eat()
                    inner = read_balanced_parens()
                    if peek() == ";":
                        eat(";")
                    if len(inner) >= 3 and inner[1] == "=" and inner[2] == ".":
                        items.append(LdsSymAssign(inner[0]))
                elif peek(1) == "=":
                    sym_name = eat()
                    eat("=")
                    rhs = []
                    while peek() not in (";", "}", None):
                        rhs.append(eat())
                    if peek() == ";":
                        eat(";")
                    if rhs == ["."]:
                        items.append(LdsSymAssign(sym_name))
                    elif len(rhs) == 1:
                        aliases[sym_name] = rhs[0]
                elif peek(1) == ":":
                    sec_name = eat()
                    eat(":")
                    if peek() == "AT":
                        eat("AT")
                        read_balanced_parens()
                    body = parse_section_body()
                    items.append(LdsOutputSection(sec_name, body))
                else:
                    raise ValueError(
                        f"unexpected token {t!r} in SECTIONS near {tokens[max(0, pos-3):pos+5]}"
                    )
            eat("}")
        elif peek(1) == "=":
            sym_name = eat()
            eat("=")
            rhs = []
            while peek() not in (";", None):
                rhs.append(eat())
            if peek() == ";":
                eat(";")
            if len(rhs) == 1:
                aliases[sym_name] = rhs[0]
        elif tok in ("OUTPUT_FORMAT", "OUTPUT_ARCH", "ENTRY", "EXTERN"):
            eat()
            if peek() == "(":
                read_balanced_parens()
            if peek() == ";":
                eat(";")
        else:
            raise ValueError(
                f"unexpected top-level token {tok!r} near {tokens[max(0, pos-3):pos+5]}"
            )

    return LdsScript(aliases=aliases, items=items)


# ── Wasm relocatable object model & parser ──────────────────────────────


@dataclasses.dataclass
class WasmSection:
    sec_id: int
    name: Optional[str]  # custom section name if sec_id == 0
    body: bytes


@dataclasses.dataclass
class DataSegment:
    name: str
    p2align: int
    flags: int
    data_flag: int  # 0=active mem 0, 1=passive, 2=active mem N
    mem_idx: int
    init_offset: Optional[int]
    data: bytes
    payload_off_in_section: int = 0


@dataclasses.dataclass
class WasmSymbol:
    kind: int
    flags: int
    name: Optional[str]
    index: Optional[int] = None      # func/global/event/table/section
    segment: Optional[int] = None    # data
    offset: Optional[int] = None     # data
    size: Optional[int] = None       # data


@dataclasses.dataclass
class Relocation:
    reloc_type: int
    offset: int
    sym_index: int
    addend: Optional[int]


@dataclasses.dataclass
class WasmObject:
    sections: List[WasmSection]
    data_sec_idx: int
    datacount_sec_idx: Optional[int]
    datacount: Optional[int]
    linking_sec_idx: int
    linking_version: int
    linking_sub_order: List[int]
    extra_linking_subs: List[Tuple[int, bytes]]
    comdat_entries: Optional[List[Tuple[str, int, List[Tuple[int, int]]]]]
    segments: List[DataSegment]
    symbols: List[WasmSymbol]
    reloc_data_sec_idx: Optional[int]
    reloc_data_target: Optional[int]
    data_relocs: List[Relocation]
    other_relocs: List[Tuple[str, List[Relocation]]]


def _parse_relocs(body: bytes) -> Tuple[int, List[Relocation]]:
    _, off = read_string(body, 0)
    target_sec, off = read_uleb(body, off)
    count, off = read_uleb(body, off)
    out: List[Relocation] = []
    for _ in range(count):
        rt = body[off]
        off += 1
        roff, off = read_uleb(body, off)
        sidx, off = read_uleb(body, off)
        addend = None
        if rt in RELOC_HAS_ADDEND:
            addend, off = read_sleb(body, off)
        out.append(Relocation(rt, roff, sidx, addend))
    if off != len(body):
        raise ValueError(f"reloc section trailing bytes: parsed {off} of {len(body)}")
    return target_sec, out


def parse_wasm_object(buf: bytes) -> WasmObject:
    if buf[:8] != b"\x00asm\x01\x00\x00\x00":
        raise ValueError("not a WebAssembly v1 binary")

    off = 8
    sections: List[WasmSection] = []
    data_sec_idx = None
    datacount_sec_idx = None
    datacount = None
    linking_sec_idx = None
    reloc_data_sec_idx = None

    while off < len(buf):
        sid = buf[off]
        off += 1
        sz, off = read_uleb(buf, off)
        body = buf[off : off + sz]
        off += sz
        name = None
        if sid == SEC_CUSTOM:
            name, _ = read_string(body, 0)
            if name == "linking":
                linking_sec_idx = len(sections)
            elif name == "reloc.DATA":
                reloc_data_sec_idx = len(sections)
        elif sid == SEC_DATA:
            data_sec_idx = len(sections)
        elif sid == SEC_DATACOUNT:
            datacount_sec_idx = len(sections)
            datacount, _ = read_uleb(body, 0)
        sections.append(WasmSection(sid, name, body))

    if data_sec_idx is None:
        raise ValueError("missing DATA section")
    if linking_sec_idx is None:
        raise ValueError("missing linking custom section")

    # Parse DATA section
    dbody = sections[data_sec_idx].body
    dcnt, p = read_uleb(dbody, 0)
    raw_segs: List[Tuple[int, int, Optional[int], bytes, int]] = []
    for _ in range(dcnt):
        dflag, p = read_uleb(dbody, p)
        mem_idx = 0
        if dflag == 0:
            if dbody[p] != 0x41:
                raise ValueError(f"expected i32.const in DATA segment, got 0x{dbody[p]:02x}")
            p += 1
            init_off, p = read_sleb(dbody, p)
            if dbody[p] != 0x0B:
                raise ValueError(f"expected end opcode 0x0b, got 0x{dbody[p]:02x}")
            p += 1
        elif dflag == 1:
            init_off = None
        elif dflag == 2:
            mem_idx, p = read_uleb(dbody, p)
            if dbody[p] != 0x41:
                raise ValueError(f"expected i32.const in DATA segment, got 0x{dbody[p]:02x}")
            p += 1
            init_off, p = read_sleb(dbody, p)
            if dbody[p] != 0x0B:
                raise ValueError(f"expected end opcode 0x0b, got 0x{dbody[p]:02x}")
            p += 1
        else:
            raise ValueError(f"unsupported DATA segment flag {dflag}")
        ssz, p = read_uleb(dbody, p)
        payload_off = p
        payload = dbody[p : p + ssz]
        p += ssz
        raw_segs.append((dflag, mem_idx, init_off, payload, payload_off))
    if p != len(dbody):
        raise ValueError(f"DATA section trailing bytes: {p} != {len(dbody)}")

    # Parse linking custom section
    lbody = sections[linking_sec_idx].body
    _, lp = read_string(lbody, 0)
    linking_version, lp = read_uleb(lbody, lp)
    if linking_version != 2:
        raise ValueError(f"unsupported linking version {linking_version}")

    linking_sub_order: List[int] = []
    extra_linking_subs: List[Tuple[int, bytes]] = []
    seg_meta: List[Tuple[str, int, int]] = []
    symbols: List[WasmSymbol] = []
    comdat_entries = None

    while lp < len(lbody):
        subid = lbody[lp]
        lp += 1
        ssz, lp = read_uleb(lbody, lp)
        sub_body = lbody[lp : lp + ssz]
        lp += ssz
        linking_sub_order.append(subid)

        if subid == WASM_SEGMENT_INFO:
            sp = 0
            cnt, sp = read_uleb(sub_body, sp)
            for _ in range(cnt):
                sn, sp = read_string(sub_body, sp)
                al, sp = read_uleb(sub_body, sp)
                fl, sp = read_uleb(sub_body, sp)
                seg_meta.append((sn, al, fl))
            if sp != len(sub_body):
                raise ValueError("SEGMENT_INFO trailing bytes")
        elif subid == WASM_SYMBOL_TABLE:
            sp = 0
            cnt, sp = read_uleb(sub_body, sp)
            for _ in range(cnt):
                kind = sub_body[sp]
                sp += 1
                flags, sp = read_uleb(sub_body, sp)
                is_undef = bool(flags & WASM_SYM_UNDEFINED)
                is_expl = bool(flags & WASM_SYM_EXPLICIT_NAME)
                if kind in (
                    WASM_SYMBOL_TYPE_FUNCTION,
                    WASM_SYMBOL_TYPE_GLOBAL,
                    WASM_SYMBOL_TYPE_EVENT,
                    WASM_SYMBOL_TYPE_TABLE,
                ):
                    idx, sp = read_uleb(sub_body, sp)
                    nm = None
                    if not is_undef or is_expl:
                        nm, sp = read_string(sub_body, sp)
                    symbols.append(WasmSymbol(kind=kind, flags=flags, name=nm, index=idx))
                elif kind == WASM_SYMBOL_TYPE_DATA:
                    nm, sp = read_string(sub_body, sp)
                    if not is_undef:
                        sidx, sp = read_uleb(sub_body, sp)
                        soff, sp = read_uleb(sub_body, sp)
                        sdim, sp = read_uleb(sub_body, sp)
                    else:
                        sidx = soff = sdim = None
                    symbols.append(
                        WasmSymbol(
                            kind=kind,
                            flags=flags,
                            name=nm,
                            segment=sidx,
                            offset=soff,
                            size=sdim,
                        )
                    )
                elif kind == WASM_SYMBOL_TYPE_SECTION:
                    sidx, sp = read_uleb(sub_body, sp)
                    symbols.append(WasmSymbol(kind=kind, flags=flags, name=None, index=sidx))
                else:
                    raise ValueError(f"unknown Wasm symbol kind {kind}")
            if sp != len(sub_body):
                raise ValueError("SYMBOL_TABLE trailing bytes")
        elif subid == WASM_COMDAT_INFO:
            sp = 0
            cnt, sp = read_uleb(sub_body, sp)
            comdat_entries = []
            for _ in range(cnt):
                cname, sp = read_string(sub_body, sp)
                cflags, sp = read_uleb(sub_body, sp)
                scnt, sp = read_uleb(sub_body, sp)
                members: List[Tuple[int, int]] = []
                for _ in range(scnt):
                    ckind = sub_body[sp]
                    sp += 1
                    cidx, sp = read_uleb(sub_body, sp)
                    members.append((ckind, cidx))
                comdat_entries.append((cname, cflags, members))
            if sp != len(sub_body):
                raise ValueError("COMDAT_INFO trailing bytes")
        else:
            extra_linking_subs.append((subid, sub_body))

    if len(seg_meta) != len(raw_segs):
        raise ValueError(f"SEGMENT_INFO count {len(seg_meta)} != DATA count {len(raw_segs)}")

    segments: List[DataSegment] = []
    for (sn, al, fl), (dflag, mem_idx, init_off, payload, payload_off) in zip(seg_meta, raw_segs):
        segments.append(
            DataSegment(
                name=sn,
                p2align=al,
                flags=fl,
                data_flag=dflag,
                mem_idx=mem_idx,
                init_offset=init_off,
                data=payload,
                payload_off_in_section=payload_off,
            )
        )

    reloc_data_target = None
    data_relocs: List[Relocation] = []
    other_relocs: List[Tuple[str, List[Relocation]]] = []
    for i, sec in enumerate(sections):
        if sec.sec_id == SEC_CUSTOM and sec.name and sec.name.startswith("reloc."):
            tsec, rlist = _parse_relocs(sec.body)
            if i == reloc_data_sec_idx:
                reloc_data_target = tsec
                data_relocs = rlist
            else:
                other_relocs.append((sec.name, rlist))

    return WasmObject(
        sections=sections,
        data_sec_idx=data_sec_idx,
        datacount_sec_idx=datacount_sec_idx,
        datacount=datacount,
        linking_sec_idx=linking_sec_idx,
        linking_version=linking_version,
        linking_sub_order=linking_sub_order,
        extra_linking_subs=extra_linking_subs,
        comdat_entries=comdat_entries,
        segments=segments,
        symbols=symbols,
        reloc_data_sec_idx=reloc_data_sec_idx,
        reloc_data_target=reloc_data_target,
        data_relocs=data_relocs,
        other_relocs=other_relocs,
    )


# ── Layout engine & binary rewriter ─────────────────────────────────────


def _is_start_boundary_name(name: str) -> bool:
    return (
        name.startswith("__start_")
        or name.startswith("_s")
        or name.endswith("_start")
        or name.endswith("_begin")
        or name == "_text"
    )


def _is_end_boundary_name(name: str) -> bool:
    return (
        name.startswith("__stop_")
        or name.startswith("__end_")
        or name.startswith("_e")
        or name.endswith("_end")
        or name.endswith("_stop")
    )


def _align_up(val: int, align: int) -> int:
    if align <= 1:
        return val
    return (val + align - 1) & ~(align - 1)


def _align_to_p2(align: int) -> int:
    if align <= 1:
        return 0
    if (align & (align - 1)) != 0:
        raise ValueError(f"non-power-of-two alignment {align}")
    return align.bit_length() - 1


def _matches_any(seg_name: str, patterns: Sequence[str]) -> bool:
    for pat in patterns:
        if fnmatch.fnmatchcase(seg_name, pat):
            return True
    return False


def _rewrite_name_section(body: bytes, out_segs: Sequence[DataSegment]) -> bytes:
    """Update subsection 9 (data segment names) in the custom `name` section."""
    sec_name, p = read_string(body, 0)
    assert sec_name == "name"
    out = bytearray()
    out += write_string("name")
    while p < len(body):
        subid = body[p]
        p += 1
        ssz, p = read_uleb(body, p)
        sub_body = body[p : p + ssz]
        p += ssz
        if subid == WASM_NAMES_DATA_SEGMENT:
            new_sub = bytearray()
            new_sub += write_uleb(len(out_segs))
            for idx, seg in enumerate(out_segs):
                new_sub += write_uleb(idx)
                new_sub += write_string(seg.name)
            out.append(subid)
            out += write_uleb(len(new_sub))
            out += new_sub
        else:
            out.append(subid)
            out += write_uleb(len(sub_body))
            out += sub_body
    return bytes(out)


def apply_lds_bytes(raw: bytes, script: LdsScript) -> bytes:
    obj = parse_wasm_object(raw)
    in_segs = obj.segments
    claimed = [False] * len(in_segs)

    out_segs: List[DataSegment] = []
    # old_seg_idx -> (new_seg_idx, byte_offset_in_new_seg) | None (discarded)
    old_to_new: Dict[int, Optional[Tuple[int, int]]] = {}
    # sym_name -> (new_seg_idx, byte_offset_in_new_seg)
    resolved_syms: Dict[str, Tuple[int, int]] = {}

    def record_sym(name: str, binding: Tuple[int, int]) -> None:
        # First matching definition wins (handles duplicate .notes in vmlinux.lds).
        if name not in resolved_syms:
            resolved_syms[name] = binding

    # Track boundary symbols sitting between non-empty output segments:
    # each entry is (name, is_from_empty_section).
    pending_before_first: List[str] = []
    pending_gap: List[Tuple[str, bool]] = []
    prev_out_idx: Optional[int] = None

    def flush_gap(next_out_idx: Optional[int]) -> None:
        nonlocal pending_gap
        if not pending_gap:
            return
        assert prev_out_idx is not None
        prev_end = (prev_out_idx, len(out_segs[prev_out_idx].data))
        top_level_names = [nm for nm, from_empty in pending_gap if not from_empty]
        has_top_end = any(_is_end_boundary_name(nm) for nm in top_level_names)
        for nm, from_empty in pending_gap:
            if (
                not from_empty
                and next_out_idx is not None
                and _is_start_boundary_name(nm)
                and not (has_top_end and _pair_shares_gap(nm, top_level_names))
            ):
                record_sym(nm, (next_out_idx, 0))
            else:
                record_sym(nm, prev_end)
        pending_gap = []

    def _pair_shares_gap(start_name: str, gap_names: Sequence[str]) -> bool:
        """True if start_name's matching stop/end symbol also lives in gap_names."""
        candidates = []
        if start_name.startswith("__start_"):
            stem = start_name[len("__start_") :]
            candidates.extend([f"__stop_{stem}", f"__end_{stem}"])
        if start_name.endswith("_start"):
            stem = start_name[: -len("_start")]
            candidates.extend([f"{stem}_stop", f"{stem}_end"])
        if start_name.endswith("_begin"):
            stem = start_name[: -len("_begin")]
            candidates.append(f"{stem}_end")
        if start_name.startswith("_s") and len(start_name) > 2:
            candidates.append("_e" + start_name[2:])
        return any(c in gap_names for c in candidates)

    for item in script.items:
        if isinstance(item, LdsAlign):
            continue
        if isinstance(item, LdsSymAssign):
            if prev_out_idx is None:
                pending_before_first.append(item.name)
            else:
                pending_gap.append((item.name, False))
            continue

        assert isinstance(item, LdsOutputSection)
        if item.name == "/DISCARD/":
            for b in item.body:
                if isinstance(b, LdsInputSpec):
                    for i, seg in enumerate(in_segs):
                        if not claimed[i] and _matches_any(seg.name, b.patterns):
                            claimed[i] = True
                            old_to_new[i] = None
            continue

        # Regular output section: collect matched input segments in script order.
        cursor = 0
        payload = bytearray()
        max_p2align = 0
        has_keep = False
        placed: List[Tuple[int, int]] = []
        sec_syms: List[Tuple[str, int]] = []
        pending_align = 1

        for b in item.body:
            if isinstance(b, LdsAlign):
                if b.align > 1:
                    new_cursor = _align_up(cursor, b.align)
                    if new_cursor > cursor:
                        payload.extend(b"\x00" * (new_cursor - cursor))
                        cursor = new_cursor
                    max_p2align = max(max_p2align, _align_to_p2(b.align))
                    pending_align = max(pending_align, b.align)
            elif isinstance(b, LdsSymAssign):
                sec_syms.append((b.name, cursor))
            elif isinstance(b, LdsInputSpec):
                matches: List[Tuple[int, DataSegment]] = []
                for i, seg in enumerate(in_segs):
                    if not claimed[i] and _matches_any(seg.name, b.patterns):
                        claimed[i] = True
                        matches.append((i, seg))
                if b.sort_by_name:
                    matches.sort(key=lambda pair: pair[1].name)
                if b.keep and matches:
                    has_keep = True
                for i, seg in matches:
                    align = max(pending_align, 1 << seg.p2align)
                    pending_align = 1
                    new_cursor = _align_up(cursor, align)
                    if new_cursor > cursor:
                        payload.extend(b"\x00" * (new_cursor - cursor))
                        cursor = new_cursor
                    placed.append((i, cursor))
                    payload.extend(seg.data)
                    cursor += len(seg.data)
                    max_p2align = max(max_p2align, seg.p2align)

        if not placed:
            # Empty output section: bind all its symbols together at the boundary.
            for sname, _ in sec_syms:
                if prev_out_idx is None:
                    pending_before_first.append(sname)
                else:
                    pending_gap.append((sname, True))
            continue

        new_idx = len(out_segs)
        # Preserve any flags common to input segments plus RETAIN for KEEP()
        out_flags = WASM_SEG_FLAG_RETAIN if has_keep else 0
        out_segs.append(
            DataSegment(
                name=item.name,
                p2align=max_p2align,
                flags=out_flags,
                data_flag=0,
                mem_idx=0,
                init_offset=0,
                data=bytes(payload),
            )
        )
        for old_i, sub_off in placed:
            old_to_new[old_i] = (new_idx, sub_off)

        # Flush symbols waiting for the first/next segment
        if prev_out_idx is None:
            for nm in pending_before_first:
                record_sym(nm, (new_idx, 0))
            pending_before_first = []
        else:
            flush_gap(new_idx)

        for sname, soff in sec_syms:
            record_sym(sname, (new_idx, soff))

        prev_out_idx = new_idx

    # Append all unmatched input segments verbatim so --gc-sections still works.
    for i, seg in enumerate(in_segs):
        if claimed[i]:
            continue
        new_idx = len(out_segs)
        out_segs.append(
            DataSegment(
                name=seg.name,
                p2align=seg.p2align,
                flags=seg.flags,
                data_flag=seg.data_flag,
                mem_idx=seg.mem_idx,
                init_offset=0,
                data=seg.data,
            )
        )
        old_to_new[i] = (new_idx, 0)

    if not out_segs:
        raise ValueError("all DATA segments were discarded; cannot bind linker symbols")

    if prev_out_idx is None:
        for nm in pending_before_first:
            record_sym(nm, (0, 0))
    else:
        flush_gap(None)

    # ── Remap reloc.DATA and validate zero live refs to discarded symbols ──

    discarded_old_segs = {i for i, v in old_to_new.items() if v is None}
    discarded_sym_indices = {
        idx
        for idx, sym in enumerate(obj.symbols)
        if sym.kind == WASM_SYMBOL_TYPE_DATA
        and not (sym.flags & WASM_SYM_UNDEFINED)
        and sym.segment in discarded_old_segs
    }

    # Verify non-DATA relocations (e.g. reloc.CODE) never reference discarded symbols
    for rname, rlist in obj.other_relocs:
        for rel in rlist:
            if rel.sym_index in discarded_sym_indices:
                sym = obj.symbols[rel.sym_index]
                raise ValueError(
                    f"{rname} references discarded symbol {sym.name!r} (sym#{rel.sym_index})"
                )

    # Build lookup from old DATA-section byte offset -> old segment index
    old_ranges = [
        (s.payload_off_in_section, s.payload_off_in_section + len(s.data), i)
        for i, s in enumerate(in_segs)
    ]
    old_starts = [r[0] for r in old_ranges]

    # Serialize new DATA section to learn exact new payload_off_in_section
    new_data_body = bytearray()
    new_data_body += write_uleb(len(out_segs))
    cur_init_off = 0
    for seg in out_segs:
        if seg.data_flag == 0:
            cur_init_off = _align_up(cur_init_off, 1 << seg.p2align)
            seg.init_offset = cur_init_off
            new_data_body += write_uleb(0)
            new_data_body.append(0x41)
            new_data_body += write_sleb(cur_init_off)
            new_data_body.append(0x0B)
            cur_init_off += len(seg.data)
        elif seg.data_flag == 1:
            new_data_body += write_uleb(1)
        elif seg.data_flag == 2:
            cur_init_off = _align_up(cur_init_off, 1 << seg.p2align)
            seg.init_offset = cur_init_off
            new_data_body += write_uleb(2)
            new_data_body += write_uleb(seg.mem_idx)
            new_data_body.append(0x41)
            new_data_body += write_sleb(cur_init_off)
            new_data_body.append(0x0B)
            cur_init_off += len(seg.data)
        else:
            raise ValueError(f"unsupported data_flag {seg.data_flag}")
        new_data_body += write_uleb(len(seg.data))
        seg.payload_off_in_section = len(new_data_body)
        new_data_body += seg.data

    # Remap & filter reloc.DATA, then sort ascending by new offset
    new_data_relocs: List[Relocation] = []
    for rel in obj.data_relocs:
        k = bisect.bisect_right(old_starts, rel.offset) - 1
        if k < 0 or not (old_ranges[k][0] <= rel.offset < old_ranges[k][1]):
            raise ValueError(f"reloc.DATA offset 0x{rel.offset:x} falls outside all DATA segments")
        old_seg_start, _, old_seg_idx = old_ranges[k]
        mapping = old_to_new[old_seg_idx]
        if mapping is None:
            # Relocation inside a discarded segment: drop it.
            continue
        if rel.sym_index in discarded_sym_indices:
            sym = obj.symbols[rel.sym_index]
            raise ValueError(
                f"reloc.DATA in kept seg#{old_seg_idx} references discarded symbol "
                f"{sym.name!r} (sym#{rel.sym_index})"
            )
        new_seg_idx, sub_off = mapping
        in_seg_off = rel.offset - old_seg_start
        new_off = out_segs[new_seg_idx].payload_off_in_section + sub_off + in_seg_off
        new_data_relocs.append(
            Relocation(rel.reloc_type, new_off, rel.sym_index, rel.addend)
        )
    new_data_relocs.sort(key=lambda r: r.offset)

    # ── Remap SYMBOL_TABLE (preserving exact symbol count & indices) ────

    # Pass 1: remap existing defined DATA symbols & convert discarded ones
    for idx, sym in enumerate(obj.symbols):
        if sym.kind != WASM_SYMBOL_TYPE_DATA:
            continue
        if sym.flags & WASM_SYM_UNDEFINED:
            continue
        assert sym.segment is not None and sym.offset is not None
        mapping = old_to_new[sym.segment]
        if mapping is None:
            # Discarded unreferenced symbol: make uniquely-named WEAK UNDEFINED
            # (never LOCAL UNDEFINED, and unique so two formerly-static symbols
            # from different TUs do not collide in the non-local symbol table).
            sym.name = f"__wasm_lds_discarded_{idx}"
            sym.flags = (
                (
                    sym.flags
                    & ~(
                        WASM_SYM_BINDING_LOCAL
                        | WASM_SYM_EXPORTED
                        | WASM_SYM_NO_STRIP
                        | WASM_SYM_ABSOLUTE
                    )
                )
                | WASM_SYM_UNDEFINED
                | WASM_SYM_BINDING_WEAK
            )
            sym.segment = None
            sym.offset = None
            sym.size = None
        else:
            new_seg_idx, sub_off = mapping
            sym.segment = new_seg_idx
            sym.offset = sym.offset + sub_off

    # Pass 2: resolve undefined DATA symbols from SECTIONS{} brackets
    for sym in obj.symbols:
        if sym.kind != WASM_SYMBOL_TYPE_DATA:
            continue
        if not (sym.flags & WASM_SYM_UNDEFINED):
            continue
        if sym.name in resolved_syms:
            new_seg_idx, new_off = resolved_syms[sym.name]
            sym.flags = (
                (sym.flags & ~(WASM_SYM_UNDEFINED | WASM_SYM_ABSOLUTE | WASM_SYM_BINDING_WEAK))
                | WASM_SYM_VISIBILITY_HIDDEN
            )
            sym.segment = new_seg_idx
            sym.offset = new_off
            sym.size = 0

    # Pass 3: resolve top-level aliases (e.g. jiffies = jiffies_64)
    defined_data_by_name: Dict[str, WasmSymbol] = {
        sym.name: sym
        for sym in obj.symbols
        if sym.kind == WASM_SYMBOL_TYPE_DATA
        and sym.name is not None
        and not (sym.flags & WASM_SYM_UNDEFINED)
    }
    for sym in obj.symbols:
        if sym.kind != WASM_SYMBOL_TYPE_DATA or sym.name is None:
            continue
        if sym.name not in script.aliases:
            continue
        target_name = script.aliases[sym.name]
        target = defined_data_by_name.get(target_name)
        if target is None:
            raise ValueError(f"alias {sym.name} = {target_name}: target symbol not defined")
        sym.flags = (
            (sym.flags & ~(WASM_SYM_UNDEFINED | WASM_SYM_ABSOLUTE | WASM_SYM_BINDING_WEAK))
            | WASM_SYM_VISIBILITY_HIDDEN
        )
        sym.segment = target.segment
        sym.offset = target.offset
        sym.size = 0

    # ── Rebuild linking custom section ──────────────────────────────────

    def serialize_seg_info() -> bytes:
        b = bytearray()
        b += write_uleb(len(out_segs))
        for seg in out_segs:
            b += write_string(seg.name)
            b += write_uleb(seg.p2align)
            b += write_uleb(seg.flags)
        return bytes(b)

    def serialize_symtab() -> bytes:
        b = bytearray()
        b += write_uleb(len(obj.symbols))
        for sym in obj.symbols:
            b.append(sym.kind)
            b += write_uleb(sym.flags)
            if sym.kind in (
                WASM_SYMBOL_TYPE_FUNCTION,
                WASM_SYMBOL_TYPE_GLOBAL,
                WASM_SYMBOL_TYPE_EVENT,
                WASM_SYMBOL_TYPE_TABLE,
            ):
                assert sym.index is not None
                b += write_uleb(sym.index)
                if sym.name is not None:
                    b += write_string(sym.name)
            elif sym.kind == WASM_SYMBOL_TYPE_DATA:
                assert sym.name is not None
                b += write_string(sym.name)
                if not (sym.flags & WASM_SYM_UNDEFINED):
                    assert sym.segment is not None and sym.offset is not None and sym.size is not None
                    b += write_uleb(sym.segment)
                    b += write_uleb(sym.offset)
                    b += write_uleb(sym.size)
            elif sym.kind == WASM_SYMBOL_TYPE_SECTION:
                assert sym.index is not None
                b += write_uleb(sym.index)
            else:
                raise ValueError(f"unknown symbol kind {sym.kind}")
        return bytes(b)

    def serialize_comdat() -> bytes:
        assert obj.comdat_entries is not None
        b = bytearray()
        b += write_uleb(len(obj.comdat_entries))
        for cname, cflags, members in obj.comdat_entries:
            new_members: List[Tuple[int, int]] = []
            seen = set()
            for ckind, cidx in members:
                if ckind == WASM_COMDAT_DATA:
                    mapping = old_to_new.get(cidx)
                    if mapping is None:
                        continue
                    pair = (ckind, mapping[0])
                else:
                    pair = (ckind, cidx)
                if pair not in seen:
                    seen.add(pair)
                    new_members.append(pair)
            b += write_string(cname)
            b += write_uleb(cflags)
            b += write_uleb(len(new_members))
            for ckind, cidx in new_members:
                b.append(ckind)
                b += write_uleb(cidx)
        return bytes(b)

    extra_iter = iter(obj.extra_linking_subs)
    new_linking_body = bytearray()
    new_linking_body += write_string("linking")
    new_linking_body += write_uleb(obj.linking_version)
    for subid in obj.linking_sub_order:
        if subid == WASM_SEGMENT_INFO:
            sub_payload = serialize_seg_info()
        elif subid == WASM_SYMBOL_TABLE:
            sub_payload = serialize_symtab()
        elif subid == WASM_COMDAT_INFO:
            sub_payload = serialize_comdat()
        else:
            esubid, sub_payload = next(extra_iter)
            assert esubid == subid
        new_linking_body.append(subid)
        new_linking_body += write_uleb(len(sub_payload))
        new_linking_body += sub_payload

    # ── Rebuild reloc.DATA section ──────────────────────────────────────

    new_reloc_data_body = None
    if obj.reloc_data_sec_idx is not None:
        assert obj.reloc_data_target is not None
        rd = bytearray()
        rd += write_string("reloc.DATA")
        rd += write_uleb(obj.reloc_data_target)
        rd += write_uleb(len(new_data_relocs))
        for rel in new_data_relocs:
            rd.append(rel.reloc_type)
            rd += write_uleb(rel.offset)
            rd += write_uleb(rel.sym_index)
            if rel.addend is not None:
                rd += write_sleb(rel.addend)
        new_reloc_data_body = bytes(rd)

    # ── Assemble final Wasm module ──────────────────────────────────────

    out = bytearray(b"\x00asm\x01\x00\x00\x00")
    for idx, sec in enumerate(obj.sections):
        if idx == obj.data_sec_idx:
            body = bytes(new_data_body)
        elif idx == obj.datacount_sec_idx:
            body = write_uleb(len(out_segs))
        elif idx == obj.linking_sec_idx:
            body = bytes(new_linking_body)
        elif idx == obj.reloc_data_sec_idx:
            assert new_reloc_data_body is not None
            body = new_reloc_data_body
        elif sec.sec_id == SEC_CUSTOM and sec.name == "name":
            body = _rewrite_name_section(sec.body, out_segs)
        else:
            body = sec.body
        out.append(sec.sec_id)
        out += write_uleb(len(body))
        out += body

    return bytes(out)


def apply_lds_file(in_path: str, lds_path: str, out_path: str) -> None:
    raw = pathlib.Path(in_path).read_bytes()
    lds_text = pathlib.Path(lds_path).read_text(encoding="utf-8")
    script = parse_lds(lds_text)
    result = apply_lds_bytes(raw, script)
    pathlib.Path(out_path).write_bytes(result)


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description="Apply GNU-ld SECTIONS{} script to a stock relocatable wasm .o"
    )
    ap.add_argument("--lds", required=True, help="Path to vmlinux.lds linker script")
    ap.add_argument("input", help="Input relocatable wasm .o (from stock wasm-ld -r)")
    ap.add_argument("output", nargs="?", help="Output wasm .o (default: overwrite input)")
    args = ap.parse_args(argv)
    out_path = args.output or args.input
    apply_lds_file(args.input, args.lds, out_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
