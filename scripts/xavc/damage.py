# damage.py <in.mxf> <out dir>: the four damaged fixtures. The KLV structure and the parameter sets stay whole; only slice data changes.
import sys
data, out = open(sys.argv[1], 'rb').read(), sys.argv[2]
PICTURE = bytes.fromhex('060e2b34010201010d01030115')


def pictures():
    o, found = 0, []
    while o + 17 < len(data):
        n = data[o + 16]; size, head = (n, 17) if n < 128 else (int.from_bytes(data[o + 17:o + 17 + (n & 127)], 'big'), 17 + (n & 127))
        if data[o:o + 13] == PICTURE: found.append((o + head, size))
        o += head + size
    return found


def broken(frames):
    b = bytearray(data)
    for at, size in frames:
        i = at
        while (i := data.find(b'\0\0\1', i, at + size)) >= 0:
            i += 3
            if data[i] & 31 in (1, 5):          # a coded slice: from its second byte to the next start code
                end = data.find(b'\0\0\1', i, at + size); end = at + size if end < 0 else end
                b[i + 1:end] = bytes((j * 197 + (j >> 7)) % 251 + 4 for j in range(end - i - 1))   # 4 to 254: never a start code
    return b


p = pictures(); assert len(p) == 96, len(p)
for name, b in (('bad_1', broken(p[40:41])), ('bad_24', broken(p[40:64])), ('bad_all', broken(p)), ('truncated', data[:p[57][0] + p[57][1] // 2])):
    open(f'{out}/{name}.mxf', 'wb').write(b)
