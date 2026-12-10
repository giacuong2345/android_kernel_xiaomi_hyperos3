#!/usr/bin/env python3
"""
Optional Adreno 650 overclock for SM8250 (kona v2 / v2.1).

Adds new top GPU power levels to every speed-bin table in
kona-v2-gpu.dtsi (kona-v2.1 inherits it):

    820 MHz  @ RPMH level 352 (NOM_L3)
    670 MHz  @ NOM_L1          (only added to bins that lack it, e.g. bin 0)

Values were validated on-device with KonaBess. The GMU maps a voltage
level to the first hardware ARC level >= the requested one, so 352 is
rounded up if the rail does not expose it.

New levels copy the bus votes and ACD value of the bin's current top
level. qcom,initial-pwrlevel and qcom,throttle-pwrlevel are shifted so
they keep pointing at the same frequencies as before.

With --floor it also adds a low-power floor level below 305 MHz:

    257 MHz  @ MIN_SVS (48)

It is inserted just above the bin's 0 Hz slumber level and copies the bus
votes and ACD value of the 305 MHz level. qcom,initial-pwrlevel is moved to
it, so the GPU also wakes from slumber at 257 MHz. Light loads (UI, video) can then
run the GPU slower. If the GX rail does not expose MIN_SVS the GMU rounds
it up to LOW_SVS, so the worst case is the stock voltage at a lower clock.

usage: patch_gpu_oc.py [--oc] [--floor] path/to/kona-v2-gpu.dtsi
       (no option = --oc, for compatibility)
"""
import re
import sys

# (frequency in Hz, RPMH voltage level)
OC_LEVELS = [
    (820000000, 352),   # NOM_L3
    (670000000, 320),   # NOM_L1
]
FLOOR_LEVEL = (257000000, 48)  # MIN_SVS
KGSL_MAX_PWRLEVELS = 10


def fail(msg):
    sys.exit("[!] patch_gpu_oc: " + msg)


def node_end(s, start):
    """Index just past the '};' closing the node whose '{' is at/after start."""
    i = s.index("{", start)
    depth = 0
    while i < len(s):
        if s[i] == "{":
            depth += 1
        elif s[i] == "}":
            depth -= 1
            if depth == 0:
                end = s.index(";", i) + 1
                return end
        i += 1
    fail("unbalanced braces")


def patch_opp_table(s, levels):
    m = re.search(r"gpu_opp_table_v2: gpu-opp-table_v2 \{\n", s)
    if not m:
        fail("gpu_opp_table_v2 not found")
    table_end = node_end(s, m.start())
    table = s[m.start():table_end]
    add = ""
    for hz, lvl in levels:
        if "opp-%d {" % hz in table:
            continue
        add += ("\n\t\topp-%d {\n"
                "\t\t\topp-hz = /bits/ 64 <%d>;\n"
                "\t\t\topp-microvolt = <%d>;\n"
                "\t\t};\n") % (hz, hz, lvl)
    insert_at = m.end() + len('\t\tcompatible = "operating-points-v2";\n')
    if s[m.end():insert_at] != '\t\tcompatible = "operating-points-v2";\n':
        fail("unexpected gpu_opp_table_v2 layout")
    return s[:insert_at] + add + s[insert_at:]


def split_bin(block):
    levels = []
    for m in re.finditer(r"\t\t\tqcom,gpu-pwrlevel@(\d+) \{", block):
        end = node_end(block, m.start())
        levels.append(block[m.start():end])
    if not levels:
        fail("bin without power levels")
    head = block[:block.index(levels[0])]
    tail = block[block.index(levels[-1]) + len(levels[-1]):]
    return head, levels, tail


def join_bin(head, levels, tail):
    if len(levels) > KGSL_MAX_PWRLEVELS:
        fail("too many power levels (%d)" % len(levels))
    body = ""
    for idx, l in enumerate(levels):
        l = re.sub(r"qcom,gpu-pwrlevel@\d+ \{", "qcom,gpu-pwrlevel@%d {" % idx, l)
        l = re.sub(r"reg = <\d+>;", "reg = <%d>;" % idx, l, count=1)
        body += l + ("\n\n" if idx < len(levels) - 1 else "")
    return head + body + tail


def freq_of(level):
    return int(re.search(r"qcom,gpu-freq = <(\d+)>;", level).group(1))


def patch_bin_floor(block):
    head, levels, tail = split_bin(block)
    freqs = [freq_of(l) for l in levels]
    hz = FLOOR_LEVEL[0]
    if hz in freqs:
        return block
    if freqs[-1] != 0 or len(levels) < 2:
        fail("bin does not end with a 0 Hz level")
    lowest = levels[-2]
    if freq_of(lowest) <= hz:
        fail("floor %d not below lowest level %d" % (hz, freq_of(lowest)))
    new = re.sub(r"qcom,gpu-freq = <\d+>;", "qcom,gpu-freq = <%d>;" % hz, lowest)
    # Wake the GPU at the new floor too (stock bins already start at their
    # lowest real level); the governor ramps up within one sample window.
    head = re.sub(r"(qcom,initial-pwrlevel = <)\d+(>;)",
                  lambda m: "%s%d%s" % (m.group(1), len(levels) - 1, m.group(2)),
                  head)
    return join_bin(head, levels[:-1] + [new, levels[-1]], tail)


def patch_bin(block):
    head, levels, tail = split_bin(block)
    freqs = [freq_of(l) for l in levels]
    top = levels[0]
    new = []
    for hz, _ in OC_LEVELS:
        if hz in freqs:
            continue
        if hz <= freqs[0]:
            fail("OC level %d not above current top %d" % (hz, freqs[0]))
        new.append(re.sub(r"qcom,gpu-freq = <\d+>;",
                          "qcom,gpu-freq = <%d>;" % hz, top))
    if not new:
        return block

    shift = len(new)
    for prop in ("qcom,initial-pwrlevel", "qcom,throttle-pwrlevel"):
        head = re.sub(r"(%s = <)(\d+)(>;)" % re.escape(prop),
                      lambda m: "%s%d%s" % (m.group(1), int(m.group(2)) + shift,
                                            m.group(3)), head)
    return join_bin(head, new + levels, tail)


def patch_bins(s, fn):
    out, pos, nbins = "", 0, 0
    for m in re.finditer(r"\t\tqcom,gpu-pwrlevels-\d+ \{", s):
        end = node_end(s, m.start())
        out += s[pos:m.start()] + fn(s[m.start():end])
        pos = end
        nbins += 1
    out += s[pos:]
    if nbins == 0:
        fail("no qcom,gpu-pwrlevels-N bins found")
    return out, nbins


def main():
    args = sys.argv[1:]
    opts = [a for a in args if a.startswith("--")]
    files = [a for a in args if not a.startswith("--")]
    if len(files) != 1 or any(o not in ("--oc", "--floor") for o in opts):
        fail("usage: patch_gpu_oc.py [--oc] [--floor] kona-v2-gpu.dtsi")
    do_oc = "--oc" in opts or not opts
    do_floor = "--floor" in opts
    path = files[0]
    s = open(path).read()

    if do_oc:
        if "opp-%d {" % OC_LEVELS[0][0] in s:
            print("[i] patch_gpu_oc: overclock already applied")
        else:
            s = patch_opp_table(s, OC_LEVELS)
            s, nbins = patch_bins(s, patch_bin)
            print("[+] patch_gpu_oc: added %s MHz to %d speed bins" %
                  ("/".join(str(hz // 1000000) for hz, _ in OC_LEVELS), nbins))

    if do_floor:
        if "opp-%d {" % FLOOR_LEVEL[0] in s:
            print("[i] patch_gpu_oc: floor level already applied")
        else:
            s = patch_opp_table(s, [FLOOR_LEVEL])
            s, nbins = patch_bins(s, patch_bin_floor)
            print("[+] patch_gpu_oc: added %d MHz floor to %d speed bins" %
                  (FLOOR_LEVEL[0] // 1000000, nbins))

    open(path, "w").write(s)


if __name__ == "__main__":
    main()
