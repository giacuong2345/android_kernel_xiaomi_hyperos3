#!/usr/bin/env python3
"""
Optional DisplayPort Alt Mode (video out over USB-C) for SM8250 phones.

The SoC's DP controller, the combined USB3/DP PHY and the FSA4480 SBU
switch (DP AUX) are all present on these boards, and the DP driver is
built (CONFIG_DRM_MSM_DP). Xiaomi only disables the DP block in the device
tree, so this:

  - sets &sde_dp to status = "ok"
  - adds &sde_dp to the connectors of &mdss_mdp

in the device's <device>-sm8250.dtsi, as the Xiaomi Pad 5 Pro trees do.
Whether a picture actually comes out depends on the board wiring of the
USB-C port and on the vendor display HAL; neither can be checked here.

usage: patch_dp_altmode.py path/to/<device>-sm8250.dtsi
"""
import re
import sys


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    path = sys.argv[1]
    src = open(path).read()

    dp = re.compile(r'(&sde_dp\s*\{[^}]*?status\s*=\s*)"disabled"(\s*;)')
    if '&sde_dp' not in src:
        sys.exit(f"[-] {path}: no &sde_dp override found")
    out, n = dp.subn(r'\1"ok"\2', src, count=1)
    if n == 0 and not re.search(r'&sde_dp\s*\{[^}]*"ok"', src):
        sys.exit(f"[-] {path}: unexpected &sde_dp block")

    conn = re.compile(r'(&mdss_mdp\s*\{[^}]*?connectors\s*=\s*<)([^>]*)(>)')
    m = conn.search(out)
    if not m:
        sys.exit(f"[-] {path}: no &mdss_mdp connectors list found")
    if '&sde_dp' not in m.group(2).split():
        out = out[:m.start(2)] + '&sde_dp ' + m.group(2) + out[m.end(2):]

    open(path, 'w').write(out)
    print(f"[+] {path}: DisplayPort Alt Mode enabled")


if __name__ == '__main__':
    main()
