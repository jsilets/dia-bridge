#!/usr/bin/python3
# xref.py BINARY ADDR...  : finds code in the arm64 __TEXT,__text of BINARY that refers to ADDR.
# It finds ADRP+ADD/LDR pairs (ADDR, and ADDR-0x20 for Swift string literals) and BL/B calls to ADDR.
# For each hit it prints the instruction address and the start of the function (the nearest
# earlier address that the symbol table or LC_FUNCTION_STARTS names).
# Static file analysis only. No process is touched.
import struct, sys
import numpy as np

def macho(path):
    data = open(path, 'rb').read()
    magic, cpu, sub, ftype, ncmds, size, flags, _ = struct.unpack_from('<IiiIIIII', data, 0)
    assert magic == 0xfeedfacf
    off, text, fstarts, textvm = 32, None, None, None
    for _ in range(ncmds):
        cmd, csize = struct.unpack_from('<II', data, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            segname = data[off+8:off+24].rstrip(b'\0')
            vmaddr, vmsize, fileoff = struct.unpack_from('<QQQ', data, off+24)
            nsects = struct.unpack_from('<I', data, off+64)[0]
            if segname == b'__TEXT': textvm = vmaddr
            s = off + 72
            for _ in range(nsects):
                sect = data[s:s+16].rstrip(b'\0'); seg = data[s+16:s+32].rstrip(b'\0')
                addr, sz = struct.unpack_from('<QQ', data, s+32); o = struct.unpack_from('<I', data, s+48)[0]
                if sect == b'__text' and seg == b'__TEXT': text = (addr, sz, o)
                s += 80
        if cmd == 0x26:  # LC_FUNCTION_STARTS
            doff, dsize = struct.unpack_from('<II', data, off+8); fstarts = (doff, dsize)
        off += csize
    return data, text, fstarts, textvm

def function_starts(data, fstarts, textvm):
    doff, dsize = fstarts; out = []; addr = textvm; i = doff; end = doff + dsize
    while i < end:
        v = 0; shift = 0
        while True:
            b = data[i]; i += 1; v |= (b & 0x7f) << shift; shift += 7
            if not b & 0x80: break
        if v == 0: break
        addr += v; out.append(addr)
    return np.array(out, dtype=np.uint64)

def main():
    path = sys.argv[1]; targets = [int(a, 16) for a in sys.argv[2:]]
    data, (taddr, tsize, toff), fstarts, textvm = macho(path)
    ins = np.frombuffer(data, dtype='<u4', count=tsize // 4, offset=toff)
    pc = taddr + 4 * np.arange(len(ins), dtype=np.uint64)
    starts = function_starts(data, fstarts, textvm)
    want = set()
    for t in targets: want |= {t, t - 0x20}
    hits = []
    # ADRP
    adrp = (ins & 0x9F000000) == 0x90000000
    idx = np.nonzero(adrp)[0]
    a = ins[idx].astype(np.int64)
    immlo = (a >> 29) & 3; immhi = (a >> 5) & 0x7FFFF
    imm = (immhi << 2) | immlo
    imm = np.where(imm & (1 << 20), imm - (1 << 21), imm)
    page = (pc[idx].astype(np.int64) & ~0xFFF) + (imm << 12)
    rd = a & 31
    pages = {t & ~0xFFF for t in want}
    sel = np.isin(page, list(pages))
    for i, pg, r in zip(idx[sel], page[sel], rd[sel]):
        for k in range(1, 6):
            if i + k >= len(ins): break
            x = int(ins[i + k])
            if (x & 0xFF800000) == 0x91000000 and ((x >> 5) & 31) == r:  # ADD Xd, Xn, #imm
                sh = (x >> 22) & 1; im = ((x >> 10) & 0xFFF) << (12 * sh)
                if pg + im in want: hits.append((int(pc[i + k]), 'adrp+add', pg + im)); break
            if (x & 0xFFC00000) == 0xF9400000 and ((x >> 5) & 31) == r:  # LDR Xt, [Xn, #imm]
                im = ((x >> 10) & 0xFFF) * 8
                if pg + im in want: hits.append((int(pc[i + k]), 'adrp+ldr', pg + im)); break
    # BL / B
    for op, name in ((0x94000000, 'bl'), (0x14000000, 'b')):
        m = (ins & 0xFC000000) == op
        j = np.nonzero(m)[0]
        im = (ins[j].astype(np.int64) & 0x3FFFFFF)
        im = np.where(im & (1 << 25), im - (1 << 26), im)
        dest = pc[j].astype(np.int64) + im * 4
        s2 = np.isin(dest, targets)
        for i, d in zip(j[s2], dest[s2]): hits.append((int(pc[i]), name, int(d)))
    for h, kind, t in sorted(hits):
        f = starts[np.searchsorted(starts, h, side='right') - 1] if len(starts) else 0
        print(f'0x{h:x} {kind} -> 0x{t:x}  in func 0x{int(f):x}')

main()
