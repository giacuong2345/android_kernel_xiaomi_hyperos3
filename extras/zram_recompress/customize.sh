# Needs the zram multi-comp backport (recompress attribute) in the kernel.
if [ ! -e /sys/block/zram0/recompress ]; then
  abort "! This kernel has no zram recompression support (CONFIG_ZRAM_MULTI_COMP)"
fi
ui_print "- Secondary algorithm(s):"
ui_print "  $(cat /sys/block/zram0/recomp_algorithm 2>/dev/null | tr '\n' ' ')"
set_perm "$MODPATH/service.sh" 0 0 0755
