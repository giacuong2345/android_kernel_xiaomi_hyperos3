#!/system/bin/sh
# Recompress cold zRAM pages with the secondary algorithm (zstd by default).
#
# New pages stay on the fast primary compressor (lz4/lz4kdr). Every
# INTERVAL seconds this recompresses, at low CPU priority:
#   - pages the primary compressor could not shrink ("huge" pages)
#   - pages nobody touched since the previous run ("idle" pages)
# A page that is swapped back in leaves zram, so hot data is not touched.
MODDIR=${0%/*}
Z=/sys/block/zram0
LOG=$MODDIR/recompress.log
INTERVAL=1800      # seconds between runs
MAX_PAGES=65536    # at most 256 MiB of pages per pass, bounds CPU time

log() {
  echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"
  # keep the log small
  if [ "$(wc -l < "$LOG")" -gt 300 ]; then
    tail -n 150 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

recompress() {
  # the write runs in this shell, so the kernel work inherits nice 19
  nice -n 19 sh -c "echo '$1' > $Z/recompress" 2>/dev/null
}

until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 10; done
sleep 300

[ -w "$Z/recompress" ] || { log "no recompress attribute, exiting"; exit 0; }

# Xiaomi's writeback daemon uses the idle marks when a backing device is
# set; only mark pages idle ourselves when nothing else relies on them.
OWN_IDLE=0
[ "$(cat $Z/backing_dev 2>/dev/null)" = "none" ] && OWN_IDLE=1
log "start: $(head -n1 $Z/recomp_algorithm) own_idle=$OWN_IDLE"

while true; do
  if [ "$(cat $Z/initstate)" = "1" ]; then
    before=$(awk '{print $2}' $Z/mm_stat)
    recompress "type=huge max_pages=$MAX_PAGES"
    recompress "type=idle max_pages=$MAX_PAGES"
    # mark everything now; pages still untouched next run are cold
    [ "$OWN_IDLE" = "1" ] && echo all > $Z/idle 2>/dev/null
    after=$(awk '{print $2}' $Z/mm_stat)
    log "compressed data $((before / 1048576)) -> $((after / 1048576)) MiB, pages recompressed so far: $(cat $Z/recomp_stat)"
  fi
  sleep $INTERVAL
done
