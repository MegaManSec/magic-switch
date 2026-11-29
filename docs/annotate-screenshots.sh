#!/bin/bash
# Regenerate the annotated README screenshots in docs/assets/ from the raw
# captures in docs/assets/raw/. Adds numbered yellow badges + a bottom legend,
# matching the project's existing screenshot style.
#
# Repeatable: recapture a raw screenshot into docs/assets/raw/ (or tweak the
# badge/legend config below) and re-run:
#
#   ./docs/annotate-screenshots.sh
#
# Requires ImageMagick v7 (`magick`) and the referenced macOS system fonts.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RAW="$DIR/assets/raw"
OUT="$DIR/assets"
BADGE_DIR="$(mktemp -d)"
trap 'rm -rf "$BADGE_DIR"' EXIT

YELLOW="#FFD60A"
LIGHT="#EAEAEA"
NUMFONT="/System/Library/Fonts/Supplemental/Arial Bold.ttf"   # badge + legend numbers
TEXTFONT="/System/Library/Fonts/SFNS.ttf"                     # legend body (San Francisco)

# Pre-render badge glyphs 1..15 (36px circle, centered black number).
for n in $(seq 1 15); do
  magick -size 40x40 xc:none \
    -fill "$YELLOW" -draw "circle 20,20 20,2" \
    -gravity center -font "$NUMFONT" -pointsize $(( ${#n} > 1 ? 19 : 23 )) -fill black -annotate +0+0 "$n" \
    "$BADGE_DIR/$n.png"
done

# annotate NAME BG BOTTOM_PAD LEGEND_X LEGEND_Y0 LEGEND_DY BADGES LEGEND [LEGEND_PT]
#   reads $RAW/NAME.png, writes $OUT/NAME.png
#   BADGES : newline-separated "num badge_cx badge_cy target_x target_y"
#   LEGEND : newline-separated "num|text"  (blank num => unnumbered continuation)
annotate() {
  local name="$1" bg="$2" pad="$3" lx="$4" ly0="$5" ldy="$6" badges="$7" legend="$8"
  local legpt="${9:-27}"
  local input="$RAW/$name.png" output="$OUT/$name.png"
  [ -f "$input" ] || { echo "skip $name (no raw capture in $RAW)"; return; }
  local W H; read W H < <(magick identify -format "%w %h\n" "$input")

  local args=( "$input" )
  # Pad below for an over-long legend; chop the window's 1px bottom edge first so
  # the join to the flat background is seamless.
  [ "$pad" -gt 0 ] && args+=( -gravity South -chop 0x2 -background "$bg" -gravity NorthWest -extent "${W}x$((H+pad))" )
  args+=( -gravity NorthWest )

  # Leader lines first (the badge circle is drawn on top, hiding the stub).
  args+=( -stroke "$YELLOW" -strokewidth 3 -fill none )
  while IFS= read -r b; do
    [ -z "$b" ] && continue
    set -- $b; args+=( -draw "line $2,$3 $4,$5" )
  done <<< "$badges"

  # Badges: composite pre-rendered glyphs on top of the leader stubs.
  args+=( -stroke none )
  while IFS= read -r b; do
    [ -z "$b" ] && continue
    set -- $b
    args+=( "(" "$BADGE_DIR/$1.png" -geometry "+$(($2-20))+$(($3-20))" ")" -composite )
  done <<< "$badges"

  # Legend (yellow number + light body text), one line per entry.
  local i=0
  while IFS= read -r l; do
    [ -z "$l" ] && continue
    local num="${l%%|*}" text="${l#*|}" y=$((ly0 + i*ldy))
    local nx=$(( lx - (${#num} - 1) * 15 ))
    args+=( -font "$NUMFONT" -pointsize "$legpt" -fill "$YELLOW" -annotate "+${nx}+${y}" "$num" )
    args+=( -font "$TEXTFONT" -pointsize "$legpt" -fill "$LIGHT" -annotate "+$((lx+34))+${y}" "$text" )
    i=$((i+1))
  done <<< "$legend"

  args+=( "$output" )
  magick "${args[@]}"
  echo "wrote $output ($(magick identify -format '%wx%h' "$output"))"
}

# ---- Peripherals tab ----
annotate peripheral-tab "#292929" 0 88 560 47 \
"2 988 145 988 182
3 1105 350 1105 314
1 1050 478 1082 478
4 815 204 855 204" \
"1|Register a Magic device so Magic Switch can manage and hand it off
2|Send — hand this peripheral to the other Mac
3|Remove — stop managing this peripheral
4|Battery level, live while the peripheral is connected to this Mac"

# ---- Peripherals tab: type picker (single badge) ----
annotate peripheral-type-picker "#292929" 0 88 730 47 \
"1 185 158 118 200" \
"1|Click a peripheral's icon to pick a type — or Automatic to auto-detect"

# ---- Macs tab ----
annotate macs-tab "#282828" 0 88 490 47 \
"1 938 270 938 234
2 1028 270 1028 234
3 1105 270 1105 234
4 1025 321 1064 321
5 1166 321 1136 321" \
"1|Ping — check the other Mac is reachable
2|Sync — sync your registered peripherals to that Mac
3|Remove — forget this Mac
4|Add a Mac by IP address — for networks that block Bonjour
5|Refresh — rescan the network for nearby Macs"

# ---- Other tab ----
# The tab is taller than the window, so the raw is stitched from scrolled
# captures (other-tab-{top,mid,bottom}.png). They were area selections, so
# each is shifted to line up the close button (mid +4,+6, bottom +2,+6),
# then cut where the overlaps match exactly (scroll steps of 651 and 425 px),
# clear of each capture's rounded bottom corners. other-tab-displays.png is
# a later capture at mid's scroll position (+8,-6) with the per-display wake
# button; it replaces mid down to the flat gap above Updates, where mid
# resumes 75 px lower because the old wake toggle row is gone.
# other-tab-monitor.png is a later capture of both display sections with
# their footers (+8,-987 against the stitch). It replaces the stitch from the
# gap above the display section to the gap above Updates, keeping the 67 px
# a footer leaves above the next heading. other-tab-monitor-footer.png is a
# later capture of the monitor section's footer (+10,-460 against
# other-tab-monitor.png); it takes over from the gap above that footer. The
# overlay scrollbar is painted out, and the top-right corner, which showed
# the desktop through it, is the top-left one mirrored.
if [ -f "$RAW/other-tab-top.png" ]; then
  magick \
    \( "$RAW/other-tab-top.png"      -crop 1184x858+0+0   +repage \) \
    \( "$RAW/other-tab-displays.png" -crop 1184x242+8+207 +repage \) \
    \( "$RAW/other-tab-monitor.png"  -crop 1184x723+8+113 +repage \) \
    \( "$RAW/other-tab-monitor-footer.png" -crop 1184x65+18+376 +repage \) \
    \( "$RAW/other-tab-displays.png" -crop 1184x22+8+618  +repage \) \
    \( "$RAW/other-tab-mid.png"      -crop 1184x143+4+721 +repage \) \
    \( "$RAW/other-tab-bottom.png"   -crop 1184x435+2+439 +repage \) \
    -append -fill "#1E1E1E" -draw "rectangle 1160,94 1183,2487" \
    \( "$RAW/other-tab-top.png" -crop 24x24+0+0 +repage -flop \) -geometry +1160+0 -composite \
    "$RAW/other-tab.png"
fi
annotate other-tab "#1E1E1E" 752 88 2534 47 \
"1 1028 222 1056 222
2 1028 297 1056 297
3 1028 482 1056 482
4 1028 557 1056 557
5 1028 632 1056 632
6 980 826 1008 826
7 245 1206 203 1206
8 925 1205 953 1205
9 1116 1351 1116 1391
10 1028 1479 1056 1479
11 1028 1554 1056 1554
12 278 1645 236 1645
13 940 1733 970 1733
14 1114 1968 1114 2010
15 1028 2179 1056 2179" \
"1|Open at Login — start Magic Switch when you log in
2|Bluetooth fallback — connect when the network blocks the Macs
3|Release peripherals to the other Mac when this Mac sleeps or shuts down
4|Reconnect peripherals automatically if they drop
5|Hand over peripherals paired to both Macs without re-pairing
6|Record a shortcut — send, take, or toggle every peripheral from anywhere
7|A marked display — plugging this Mac into it switches peripherals here
8|Also switch when this Mac wakes with that display connected
9|Read each monitor's input again
10|One monitor cabled to both Macs — take peripherals when it switches here
11|Send them when it switches to your other Mac
12|A monitor, with the input that shows this Mac
13|The input that shows your other Mac
14|Check for updates now
15|Install updates by themselves — downloaded in the background"

# ---- Menu (translucent material background, smaller legend) ----
annotate menu "#25272A" 150 24 405 36 \
"1 462 72 400 72
2 330 172 288 172" \
"1|Click a Mac — move all peripherals between the two
2|Click a peripheral — move just that one
 |✓ = it's on this Mac now · %% = its battery" 20
