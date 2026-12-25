#!/bin/bash
# Tests every MXF clip in this folder and saves the results to one text file beside them. Changes nothing else, sends nothing anywhere.
cd "$(dirname "$0")" || exit 1
TOOL=./decodetest RESULTS="Decode Test Results.txt"
[ -f "$TOOL" ] || { echo "The file named decodetest is missing. Keep everything in one folder."; exit 1; }
# macOS marks downloaded files, and won't run a marked tool that Apple hasn't checked. This takes the mark off this one tool.
xattr -d com.apple.quarantine "$TOOL" 2>/dev/null
chmod +x "$TOOL" 2>/dev/null
shopt -s nullglob nocaseglob; CLIPS=(*.mxf)
[ ${#CLIPS[@]} -gt 0 ] || { echo "No MXF clips here. Keep everything in one folder."; exit 1; }
echo "Testing. This takes about half a minute…"; echo
if "$TOOL" "$RESULTS" "${CLIPS[@]}"; then echo; echo "Done. Please send back the file named: $RESULTS"
else echo; echo "The test stopped early. Please send back a photo or copy of this window."; exit 1; fi
