#!/usr/bin/env python3
# Generates xview_<F>_<T>.v3: T.view(f), where f = F.view(hi:lo) + F.view(d),
# and xview{m,n}_<L>_<F>_<T>.v3, where f is loaded from a field of type L, stored in the same
# method (m) or in a #no-inline method (n).
# Results wider than 32 bits are returned one half at a time, selected by h.
import sys, os

TYPES = [(False, 1), (True, 7), (False, 8), (True, 16), (False, 17), (True, 32), (False, 32), (True, 33), (True, 64), (False, 64)]

def name(s, w):
    return {(True, 16): "short", (True, 32): "int", (True, 64): "long", (False, 8): "byte"}.get((s, w), ("i" if s else "u") + str(w))

def val(s, w, x):
    x &= (1 << w) - 1
    if s and x >= (1 << (w - 1)): x -= 1 << w
    return x

def i32(x): return val(True, 32, x)

def split(x): return (i32(x >> 32), i32(x))

def inputs(fs, fw):
    cases = [(0x123456789ABCDEF0, 0), (-0x123456789ABCDEF1, 0), ((1 << (fw - 1)) - 1, 1), (0, -1), (-1, 0)]
    out, seen = [], set()
    for x, d in cases:
        key = (val(fs, fw, x), d)
        if key in seen: continue
        seen.add(key)
        out.append((x, d))
    return out

def gen(F, T, outdir, load=None, kind='m'):
    (fs, fw), (ts, tw) = F, T
    fn, tn = name(fs, fw), name(ts, tw)
    runs = []
    for x, d in (inputs(fs, fw) if load is None else [(x, 0) for x, d in inputs(fs, fw)]):
        hi, lo = split(x)
        r = val(True, 64, val(ts, tw, val(fs, fw, val(fs, fw, x) + val(fs, fw, d))))
        a = "%d, %d" % (hi, lo) if load else "%d, %d, %d" % (hi, lo, d)
        if tw <= 32:
            runs.append("(%s)=%d" % (a, i32(r)))
        else:
            for h in (0, 1): runs.append("(%s, %d)=%d" % (a, h, i32(r >> (32 * h))))
    L = ["//@execute " + "; ".join(runs)]
    body = ["\tvar f = %s.view((long.view(hi) << 32) | u32.view(lo)) + %s.view(d);" % (fn, fn)]
    params = "hi: int, lo: int, d: int"
    fname = "xview_%s_%s.v3" % (fn, tn)
    if load:
        x = "%s.view((long.view(hi) << 32) | u32.view(lo))" % load
        params = "hi: int, lo: int"
        fname = "xview%s_%s_%s_%s.v3" % (kind, load, fn, tn)
        if kind == "m":
            L.append("class C(f: %s) { }" % load)
            body = ["\tvar f = %s.view(C.new(%s).f);" % (fn, x)]
        else:
            L += ["class C { var f: %s; }" % load, "def store(c: C, x: %s) #no-inline { c.f = x; }" % load]
            body = ["\tvar c = C.new();", "\tstore(c, %s);" % x, "\tvar f = %s.view(c.f);" % fn]
    if tw <= 32:
        L += ["def main(%s) -> int {" % params] + body + ["\treturn int.view(%s.view(f));" % tn]
    else:
        L += ["def main(%s, h: int) -> int {" % params] + body + ["\tvar r = long.view(%s.view(f));" % tn,
              "\treturn int.view(if(h == 0, r, r >> 32));"]
    L.append("}")
    with open(os.path.join(outdir, fname), "w") as fh: fh.write("\n".join(L) + "\n")

if __name__ == "__main__":
    outdir = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
    for F in TYPES:
        for T in TYPES:
            if F != T: gen(F, T, outdir)
    # same width, other signedness, then every wider type
    for load, F in [("int", (False, 32)), ("u32", (True, 32)), ("short", (False, 16)), ("u16", (True, 16)), ("i8", (False, 8)), ("byte", (True, 8))]:
        for T in TYPES:
            if T[1] > F[1]:
                for kind in 'mn': gen(F, T, outdir, load, kind)
