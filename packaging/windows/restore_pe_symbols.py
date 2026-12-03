#!/usr/bin/env python3
"""Work around rcedit corrupting lld-link executables' symbol tables.

rcedit v2.0.0 updates the COFF PointerToSymbolTable by the file-size delta
when it adds a section, but never copies the symbol data there. For
Swift/linked executables built with lld-link (-debug:dwarf in SwiftPM debug
builds) the symbol table (symbols + COFF string table holding the
`.debug_info`-style long section names) lives after the last section, so
rcedit leaves a dangling pointer and dumpbin fails with
`LNK1106: invalid file or disk full: cannot seek to 0x...`.

Usage (around the rcedit stamp in CI):

    python restore_pe_symbols.py stash  Zephyr.exe <overlay.bin>
    <rcedit Zephyr.exe --set-icon ...>
    python restore_pe_symbols.py restore Zephyr.exe <overlay.bin>

`stash` records the bytes after the last section (the symbol table area).
`restore` appends them back at EOF and points PointerToSymbolTable there;
NumberOfSymbols is unchanged. No-op when the exe has no symbol table.
Stdlib only. Fails loudly on non-PE input or unexpected layouts.
"""

import struct
import sys

PE_PTR_SYMTAB = 0x0C  # offset from e_lfanew: PEsig(4)+COFF header fields
PE_NUM_SYMBOLS = 0x10
COFF_HEADER = 20      # Machine(2), NSections(2), TimeDateStamp(4), ...
MACHINE_PE32_PLUS = 0x20B


def read_pe(path):
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 0x40 or data[:2] != b"MZ":
        raise SystemExit(f"error: {path} is not a PE (bad MZ)")
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if data[e_lfanew:e_lfanew + 4] != b"PE\0\0":
        raise SystemExit(f"error: {path} is not a PE (bad signature)")
    coff = e_lfanew + 4
    nsections = struct.unpack_from("<H", data, coff + 2)[0]
    sym_ptr, num_sym = struct.unpack_from("<II", data, coff + 8)
    opt_size = struct.unpack_from("<H", data, coff + 16)[0]
    sect_off = coff + COFF_HEADER + opt_size
    last_end = 0
    for i in range(nsections):
        off = sect_off + i * 40
        raw_size, raw_ptr = struct.unpack_from("<II", data, off + 16)
        last_end = max(last_end, raw_ptr + raw_size)
    return data, e_lfanew, sym_ptr, num_sym, last_end


def cmd_stash(exe, overlay_out):
    data, _, sym_ptr, num_sym, last_end = read_pe(exe)
    if sym_ptr == 0:
        # No symbol table: rcedit cannot corrupt what is not there.
        open(overlay_out, "wb").close()
        print(f"{exe}: no symbol table; nothing to stash")
        return
    if sym_ptr < last_end:
        raise SystemExit(
            f"error: {exe}: symbol table at {sym_ptr:#x} overlaps data "
            f"(last section ends {last_end:#x}); unexpected layout")
    with open(overlay_out, "wb") as f:
        f.write(data[sym_ptr:])
    print(f"{exe}: stashed {len(data) - sym_ptr:#x} bytes "
          f"({num_sym:#x} symbols) from {sym_ptr:#x}")


def cmd_restore(exe, overlay_in):
    data, e_lfanew, sym_ptr, num_sym, _ = read_pe(exe)
    blob = open(overlay_in, "rb").read()
    if not blob:
        # Nothing was stashed (exe had no symbol table); make sure the
        # header still agrees -- rcedit may have noted it meanwhile.
        if sym_ptr != 0 or num_sym != 0:
            raise SystemExit(
                f"error: {exe}: header changed while stashed-empty "
                f"(PtrSym={sym_ptr:#x} NumSym={num_sym:#x})")
        print(f"{exe}: no symbol table; restore is a no-op")
        return
    if sym_ptr == 0 or num_sym == 0:
        raise SystemExit(
            f"error: {exe}: overlay stashed but header has no symbol "
            f"pointer (PtrSym={sym_ptr:#x} NumSym={num_sym:#x}); "
            f"the stamper changed the layout unexpectedly")
    new_ptr = len(data)
    ba = bytearray(data)
    ba += blob
    struct.pack_into("<I", ba, e_lfanew + PE_PTR_SYMTAB, new_ptr)
    with open(exe, "wb") as f:
        f.write(ba)
    print(f"{exe}: restored symbol table at {new_ptr:#x} (+{len(blob):#x} bytes)")


def main(argv):
    if len(argv) != 4 or argv[1] not in ("stash", "restore"):
        print(__doc__)
        return 2
    if argv[1] == "stash":
        cmd_stash(argv[2], argv[3])
    else:
        cmd_restore(argv[2], argv[3])
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
