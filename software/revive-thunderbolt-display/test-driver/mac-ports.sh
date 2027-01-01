#!/bin/bash
# mac-ports.sh <seconds> <out>: ON THE MAC, beside a run, read only (ioreg): every port entry of the iMac's router (ports whose
# router has Device ID 2854 or 5485) as port:type (T lane, N host interface, P PCIe, Do display out, Di display in, - inactive),
# each time it changes. Only these fields (the full list also holds serial numbers). E.g.
#   bash test-driver/mac-ports.sh 90 runs/<run>/mac-ports-testN.txt &
end=$((SECONDS + $1)); last=
while [ $SECONDS -lt $end ]; do
  l=$(ioreg -l -w0 -r -c IOThunderboltPort | awk '
    function flush() { if ((dev == 2854 || dev == 5485 || dev == 5587) && p != "") out = out " " p ":" (a == 1 ? "T" : a == 2 ? "N" : a == 1048833 ? "P" : a == 917762 ? "Do" : a == 917761 ? "Di" : a == 0 ? "-" : a); p = "" }
    /-o IOThunderboltPort@/ {flush(); a = ""; dev = ""}
    /-o / && !/IOThunderboltPort@/ {flush()}
    /"Port Number" = / {p = $NF} /"Adapter Type" = / {a = $NF} /"Device ID" = / {dev = $NF}
    END {flush(); print (out == "" ? "iMac not listed" : "ports" out)}')
  [ "$l" != "$last" ] && { echo "$(date +%T.%N | cut -c1-12) $l" >> "$2"; last=$l; }
  sleep 0.1
done
