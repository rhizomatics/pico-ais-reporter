# ais-reporter.awk - encode an AIS !AIVDM Type 18 (Class B position report)
# sentence from GPS fields, as the Signal K aisreporter plugin does for the
# own vessel, so aggregators see the same vessel class from either source.
#
# Usage:
#   awk -v mmsi=235000000 \
#       -v lat=55.772557 -v lon=-4.857950 -v sog=0.3 -v cog=128.5 -v sec=16 \
#       -f ais-reporter.awk </dev/null
#
# lat/lon: signed decimal degrees, required. sog: knots. cog: degrees true.
# sec: UTC seconds (0-59) of the fix. A blank or unusable sog, cog or sec is
# sent as "not available".
#
# Prints the sentence without a line ending, or exits 2 with a message on
# stderr when the MMSI or position is unusable: an empty or garbled gpsctl
# reading must not put the boat at 0,0.
#
# Pure POSIX awk (no gawk extensions: no strtonum(), no and()/or()/xor()) so
# it runs under busybox awk.

function round(x) {
    return (x >= 0) ? int(x + 0.5) : -int(-x + 0.5)
}

function is_num(s) {
    return s ~ /^[-+]?[0-9]+(\.[0-9]*)?$/ || s ~ /^[-+]?\.[0-9]+$/
}

function fail(msg) {
    print "ais-reporter.awk: " msg > "/dev/stderr"
    failed = 1
    exit 2
}

# Two's complement representation of a signed value in `width` bits.
function twos(value, width,    p) {
    p = 2 ^ width
    if (value < 0) value += p
    return value
}

# MSB-first binary string of `value` in `width` bits.
function to_bin(value, width,    b, i) {
    value = twos(value, width)
    b = ""
    for (i = width - 1; i >= 0; i--)
        b = b (int(value / (2 ^ i)) % 2)
    return b
}

function bin2dec(s,    v, i) {
    v = 0
    for (i = 1; i <= length(s); i++)
        v = v * 2 + (substr(s, i, 1) + 0)
    return v
}

function xor8(a, b,    r, i, abit, bbit) {
    r = 0
    for (i = 0; i < 8; i++) {
        abit = int(a / (2 ^ i)) % 2
        bbit = int(b / (2 ^ i)) % 2
        if (abit != bbit) r += 2 ^ i
    }
    return r
}

function sixbit_armor(v) {
    v = v % 64
    return (v < 40) ? sprintf("%c", v + 48) : sprintf("%c", v + 56)
}

function nmea_checksum(body,    cs, i) {
    cs = 0
    for (i = 1; i <= length(body); i++)
        cs = xor8(cs, ord[substr(body, i, 1)])
    return sprintf("%02X", cs)
}

BEGIN {
    for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i

    if (mmsi !~ /^[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]$/)
        fail("MMSI must be 9 digits, got '" mmsi "'")
    if (!is_num(lat) || !is_num(lon))
        fail("position is not numeric: lat '" lat "' lon '" lon "'")
    lat += 0
    lon += 0
    if (lat < -90 || lat > 90 || lon < -180 || lon > 180)
        fail("position out of range: lat " lat " lon " lon)
    if (lat == 0 && lon == 0)
        fail("position is 0,0, which is what a lost fix reads as")

    sog10 = 1023                              # not available
    if (is_num(sog) && sog + 0 >= 0) {
        sog10 = round((sog + 0) * 10)
        if (sog10 > 1022) sog10 = 1022
    }

    cog10 = 3600                              # not available
    if (is_num(cog)) {
        cog10 = round((cog + 0) * 10) % 3600
        if (cog10 < 0) cog10 += 3600
    }

    ts = 60                                   # not available
    if (sec ~ /^[0-9]+$/ && sec + 0 <= 59) ts = sec + 0

    bits = ""
    bits = bits to_bin(18, 6)                 # message id: 18 (Class B position report)
    bits = bits to_bin(0, 2)                  # repeat indicator
    bits = bits to_bin(mmsi + 0, 30)          # mmsi
    bits = bits to_bin(0, 8)                  # reserved
    bits = bits to_bin(sog10, 10)
    bits = bits to_bin(0, 1)                  # position accuracy (0 = low/autonomous)
    bits = bits to_bin(round(lon * 600000), 28)
    bits = bits to_bin(round(lat * 600000), 27)
    bits = bits to_bin(cog10, 12)
    bits = bits to_bin(511, 9)                # true heading: not available
    bits = bits to_bin(ts, 6)
    bits = bits to_bin(0, 2)                  # reserved
    bits = bits to_bin(1, 1)                  # Class B unit: 1 = carrier sense (CS)
    bits = bits to_bin(0, 1)                  # display flag
    bits = bits to_bin(0, 1)                  # DSC flag
    bits = bits to_bin(0, 1)                  # band flag
    bits = bits to_bin(0, 1)                  # message 22 flag
    bits = bits to_bin(0, 1)                  # assigned mode flag
    bits = bits to_bin(0, 1)                  # RAIM flag
    bits = bits to_bin(1, 1)                  # communication state selector: ITDMA
    bits = bits "1100000000000000110"         # radio status: the fixed value for CS units

    padlen = (6 - length(bits) % 6) % 6
    for (i = 0; i < padlen; i++) bits = bits "0"

    payload = ""
    for (i = 1; i <= length(bits); i += 6)
        payload = payload sixbit_armor(bin2dec(substr(bits, i, 6)))

    body = "AIVDM,1,1,,A," payload "," padlen
    printf "!%s*%s", body, nmea_checksum(body)
}
