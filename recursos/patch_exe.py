#!/usr/bin/env python3
# Makes Rocksmith2014 load @executable_path/libRSAnyInput.dylib at launch.
#  - if it already loads libRSBypass.dylib / libRSAnyInput.dylib (any path): rewrites that path in place
#  - otherwise (e.g. original Steam executable): appends a new LC_LOAD_DYLIB in the header padding
# Usage: patch_exe.py <executable>            (or --strip <exe> to remove it, used for testing)
import sys, struct
NEW = b"@executable_path/libRSAnyInput.dylib"
LC_LOAD_DYLIB, LC_SEGMENT, LC_SEGMENT_64 = 0xC, 0x1, 0x19

def slices(d):
    if d[:4] == b"\xca\xfe\xba\xbe":
        n = struct.unpack(">I", d[4:8])[0]
        return [struct.unpack(">5I", d[8 + 20*i: 28 + 20*i])[2] for i in range(n)]
    return [0]

def cmds(d, base):
    is64 = struct.unpack("<I", d[base:base+4])[0] == 0xfeedfacf
    hdr = 32 if is64 else 28
    ncmds, sizeofcmds = struct.unpack("<II", d[base+16:base+24])
    p, out = base + hdr, []
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", d[p:p+8]); out.append((p, cmd, size)); p += size
    return is64, hdr, ncmds, sizeofcmds, out

def ours(d, p, cmd, size):
    if cmd != LC_LOAD_DYLIB: return False
    noff = struct.unpack("<I", d[p+8:p+12])[0]
    name = bytes(d[p+noff:p+size]).split(b"\0")[0]
    return name.endswith(b"/libRSBypass.dylib") or name.endswith(b"/libRSAnyInput.dylib")

def first_section_offset(d, base, is64, lst):
    best = None
    for p, cmd, size in lst:
        if cmd in (LC_SEGMENT, LC_SEGMENT_64):
            nsects = struct.unpack("<I", d[p+(64 if is64 else 48):p+(68 if is64 else 52)])[0]
            sp = p + (72 if is64 else 56)
            for _ in range(nsects):
                off = struct.unpack("<I", d[sp+(48 if is64 else 40):sp+(52 if is64 else 44)])[0]
                if off and (best is None or off < best): best = off
                sp += 80 if is64 else 68
    return best

def main():
    strip = sys.argv[1] == "--strip"
    path = sys.argv[-1]
    d = bytearray(open(path, "rb").read())
    for base in slices(d):
        is64, hdr, ncmds, sizeofcmds, lst = cmds(d, base)
        hit = [(p, c, s) for p, c, s in lst if ours(d, p, c, s)]
        end = base + hdr + sizeofcmds
        if strip:
            for p, c, s in reversed(hit):
                d[p:end] = d[p+s:end] + b"\0" * s; end -= s; ncmds -= 1; sizeofcmds -= s
            struct.pack_into("<II", d, base+16, ncmds, sizeofcmds)
            print("slice @%d: removed %d command(s)" % (base, len(hit))); continue
        if hit:
            p, c, s = hit[0]
            noff = struct.unpack("<I", d[p+8:p+12])[0]
            assert len(NEW) < s - noff, "path does not fit"
            d[p+noff:p+s] = NEW + b"\0" * (s - noff - len(NEW))
            print("slice @%d: rewrote existing load command" % base); continue
        size = (24 + len(NEW) + 1 + 7) & ~7
        limit = base + first_section_offset(d, base, is64, lst)
        if end + size > limit or any(d[end:end+size]):
            sys.exit("slice @%d: no room in header for a new load command" % base)
        d[end:end+size] = struct.pack("<IIIIII", LC_LOAD_DYLIB, size, 24, 2, 0, 0) + NEW + b"\0" * (size - 24 - len(NEW))
        struct.pack_into("<II", d, base+16, ncmds + 1, sizeofcmds + size)
        print("slice @%d: added new load command" % base)
    open(path, "wb").write(d)

main()
