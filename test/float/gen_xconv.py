#!/usr/bin/env python3
# Generates xconv_<F>_<op>.v3: one int<->float conversion of f = F.view(hi:lo),
# and xconv{m,n}_<L>_<F>_<op>.v3, where f is loaded from a field of type L, stored in the same
# method (m) or in a #no-inline method (n).
# Float results are returned as bits; results wider than 32 bits one half at a time, selected by h.
import sys, os, struct

TYPES = [(False, 1), (True, 7), (False, 8), (True, 16), (False, 17), (True, 32), (False, 32), (True, 33), (False, 47), (True, 63), (True, 64), (False, 64)]

def name(s, w):
    return {(True, 16): "short", (True, 32): "int", (True, 64): "long", (False, 8): "byte"}.get((s, w), ("i" if s else "u") + str(w))

def val(s, w, x):
    x &= (1 << w) - 1
    if s and x >= (1 << (w - 1)): x -= 1 << w
    return x

def i32(x): return val(True, 32, x)

def rne(n, p):
    if n == 0: return 0
    s, a = (-1 if n < 0 else 1), abs(n)
    shift = a.bit_length() - p
    if shift <= 0: return n
    q, r, half = a >> shift, a & ((1 << shift) - 1), 1 << (shift - 1)
    if r > half or (r == half and (q & 1)): q += 1
    return s * (q << shift)

def dbits(v): return struct.unpack('>Q', struct.pack('>d', float(v)))[0]
def fbits(v): return struct.unpack('>I', struct.pack('>f', float(v)))[0]

def sat(s, w, v):
    lo, hi = (-(1 << (w - 1)), (1 << (w - 1)) - 1) if s else (0, (1 << w) - 1)
    return max(lo, min(hi, v))

def values(fs, fw):
    xs = [0x123456789ABCDEF0, -0x123456789ABCDEF1, (1 << (fw - 1)) - 1 if fs else (1 << fw) - 1,
          -(1 << (fw - 1)) if fs else (1 << (fw - 1)), -1, 1, (1 << 24) + 1, (1 << 53) + 1, (1 << 53) + 3, 0xFFFFFFFF, -2, (1 << 63) - 1]
    out = []
    for x in xs:
        v = val(fs, fw, x)
        if v not in out: out.append(v)
    return out

# op -> (result width, body, expected(v) -> int or None for TypeCheckException or bool)
def ops(F, fw):
    return {
        "rd": (64, "u64.view(double.roundi(f))", lambda v: dbits(rne(v, 53))),
        "rf": (32, "u32.view(float.roundi(f))", lambda v: fbits(rne(v, 24))),
        "cd": (64, "u64.view(double.!(f))", lambda v: dbits(v) if rne(v, 53) == v else None),
        "cf": (32, "u32.view(float.!(f))", lambda v: fbits(v) if rne(v, 24) == v else None),
        "qd": (0, "double.?(f)", lambda v: rne(v, 53) == v),
        "qf": (0, "float.?(f)", lambda v: rne(v, 24) == v),
        "td": (fw, "%s.truncd(double.roundi(f))" % F, None),
        "tf": (fw, "%s.truncf(float.roundi(f))" % F, None),
    }

def gen(fs, fw, op, outdir, load=None, kind='m'):
    F = name(fs, fw)
    w, body, exp = ops(F, fw)[op]
    if op == "td": exp = lambda v: val(True, 64, sat(fs, fw, rne(v, 53)))
    if op == "tf": exp = lambda v: val(True, 64, sat(fs, fw, rne(v, 24)))
    runs = []
    for v in values(fs, fw):
        hi, lo = i32(v >> 32), i32(v)
        e = exp(v)
        if w == 0: runs.append("(%d, %d)=%s" % (hi, lo, "true" if e else "false"))
        elif e is None:
            for h in ((0, 1) if w > 32 else (None,)):
                runs.append("(%d, %d%s)=!TypeCheckException" % (hi, lo, "" if h is None else ", %d" % h))
        elif w > 32:
            for h in (0, 1): runs.append("(%d, %d, %d)=%d" % (hi, lo, h, i32(e >> (32 * h))))
        else: runs.append("(%d, %d)=%d" % (hi, lo, i32(e)))
    L = ["//@execute " + "; ".join(runs)]
    src = "\tvar f = %s.view((long.view(hi) << 32) | u32.view(lo));" % F
    fname = "xconv_%s_%s.v3" % (F, op)
    if load:
        if kind == 'm': L.insert(1, "class C(f: %s) { }" % load)
        else: L[1:1] = ["class C { var f: %s; }" % load, "def store(c: C, x: %s) #no-inline { c.f = x; }" % load]
        x = "%s.view((long.view(hi) << 32) | u32.view(lo))" % load
        if kind == 'm': src = "\tvar f = %s.view(C.new(%s).f);" % (F, x)
        else: src = "\tvar c = C.new();\n\tstore(c, %s);\n\tvar f = %s.view(c.f);" % (x, F)
        fname = "xconv%s_%s_%s_%s.v3" % (kind, load, F, op)
    if w == 0:
        L += ["def main(hi: int, lo: int) -> bool {", src, "\treturn %s;" % body]
    elif w > 32:
        L += ["def main(hi: int, lo: int, h: int) -> int {", src, "\tvar r = long.view(%s);" % body,
              "\treturn int.view(if(h == 0, r, r >> 32));"]
    else:
        L += ["def main(hi: int, lo: int) -> int {", src, "\treturn int.view(%s);" % body]
    L.append("}")
    with open(os.path.join(outdir, fname), "w") as fh: fh.write("\n".join(L) + "\n")

if __name__ == "__main__":
    outdir = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
    for fs, fw in TYPES:
        for op in ["rd", "rf", "cd", "cf", "qd", "qf", "td", "tf"]: gen(fs, fw, op, outdir)
    # operand loaded from memory as a type of the same width but other signedness
    for load, (fs, fw) in [("int", (False, 32)), ("u32", (True, 32)), ("long", (False, 64)), ("u64", (True, 64)), ("short", (False, 16)), ("i8", (False, 8))]:
        for op in ["rd", "rf", "qd", "qf"]:
            for kind in "mn": gen(fs, fw, op, outdir, load, kind)
