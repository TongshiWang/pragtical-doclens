"""Small PNG reader and geometry/ink scoring for DocLens renderer output."""
from dataclasses import dataclass
from math import ceil, floor, hypot
import struct
import zlib

DARK = 128


@dataclass
class Image:
    w: int
    h: int
    rgb: bytes  # composited on the same white page as Exact Layout
    ink: bytes  # 0/1 mask, row-major


def paeth(a, b, c):
    p = a + b - c
    da, db, dc = abs(p-a), abs(p-b), abs(p-c)
    return a if da <= db and da <= dc else b if db <= dc else c


def decode(path):
    data = path.read_bytes()
    if data[:8] != b'\x89PNG\r\n\x1a\n':
        raise ValueError(f'not a PNG: {path}')
    w = h = color = channels = 0
    palette = alpha = b''
    compressed = []
    pos = 8
    while pos+12 <= len(data):
        size, tag = struct.unpack_from('>I4s', data, pos)
        body = data[pos+8:pos+8+size]
        crc, = struct.unpack_from('>I', data, pos+8+size)
        if zlib.crc32(tag+body) != crc:
            raise ValueError(f'bad PNG CRC: {tag!r}')
        pos += 12+size
        if tag == b'IHDR':
            w, h, depth, color, compression, filt, interlace = struct.unpack('>IIBBBBB', body)
            channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(color, 0)
            if depth != 8 or not channels or compression or filt or interlace or not (0 < w*h <= 24_000_000):
                raise ValueError(f'unsupported PNG layout: {w}x{h}, {depth=}, {color=}, {interlace=}')
        elif tag == b'PLTE':
            palette = body
        elif tag == b'tRNS':
            alpha = body
        elif tag == b'IDAT':
            compressed.append(body)
        elif tag == b'IEND':
            break
    else:
        raise ValueError('missing PNG IEND')
    stride = w * channels
    length = (stride+1)*h
    decoder = zlib.decompressobj()
    raw = decoder.decompress(b''.join(compressed), length+1)
    if not (w and h and len(raw) == length and decoder.eof):
        raise ValueError('invalid decompressed PNG data')
    rgb = bytearray()
    prev = bytes(stride)
    for pos in range(0, length, stride+1):
        filt = raw[pos]
        row = bytearray(raw[pos+1:pos+1+stride])
        if filt == 1:
            for i in range(channels, stride):
                row[i] = (row[i] + row[i-channels]) & 255
        elif filt == 2:
            row = bytearray((a+b) & 255 for a, b in zip(row, prev))
        elif filt in (3, 4):
            for i in range(stride):
                a, b, c = (row[i-channels] if i >= channels else 0), prev[i], (prev[i-channels] if i >= channels else 0)
                row[i] = (row[i] + ((a+b)//2 if filt == 3 else paeth(a, b, c))) & 255
        elif filt:
            raise ValueError(f'invalid PNG filter: {filt}')
        prev = row
        if color == 2 and not alpha:
            rgb.extend(row)
        elif color == 6 and row[3::4].count(255) == w:
            opaque = bytearray(w*3)
            for i in range(3):
                opaque[i::3] = row[i::4]
            rgb.extend(opaque)
        else:
            if color == 3:
                pixels = ((palette[k*3:k*3+3], alpha[k] if k < len(alpha) else 255) for k in row)
            elif color in (0, 4):
                transparent = struct.unpack('>H', alpha)[0] if color == 0 and alpha else -1
                pixels = ((bytes([row[i]])*3, row[i+1] if color == 4 else 255*(row[i] != transparent))
                          for i in range(0, stride, channels))
            else:
                transparent = struct.unpack('>3H', alpha) if color == 2 and alpha else ()
                pixels = ((row[i:i+3], row[i+3] if color == 6 else 255*(tuple(row[i:i+3]) != transparent))
                          for i in range(0, stride, channels))
            for px, a in pixels:
                rgb.extend(px if a == 255 else ((v*a + 255*(255-a) + 127)//255 for v in px))
    ink = bytes(1 if 299*r+587*g+114*b < DARK*1000 else 0
                for r, g, b in zip(rgb[::3], rgb[1::3], rgb[2::3]))
    return Image(w, h, bytes(rgb), ink)


def pixel_delta(a, b):
    if (a.w, a.h) != (b.w, b.h):
        return None
    if a.rgb == b.rgb:
        return 0
    return sum(a.rgb[i:i+3] != b.rgb[i:i+3] for i in range(0, len(a.rgb), 3))


def grid(image, rect, pad=0):
    # Pixel centers in the half-open continuous rect (plus explicit tolerance).
    x0, y0, x1, y1 = rect
    return (max(0, ceil(x0*image.w-.5)-pad), max(0, ceil(y0*image.h-.5)-pad),
            min(image.w, ceil(x1*image.w-.5)+pad), min(image.h, ceil(y1*image.h-.5)+pad))


def measure(image, boxes, pad=2):
    spans = [[] for _ in range(image.h)]
    empty = covered = 0
    for box in boxes:
        l, t, r, b = grid(image, box, pad)
        hits = 0
        if r > l:
            for y in range(t, b):
                hits += image.ink.count(1, y*image.w+l, y*image.w+r)
                spans[y].append((l, r))
        empty += not hits
    for y, row in enumerate(spans):
        end = 0
        for l, r in sorted(row):
            if r > end:
                covered += image.ink.count(1, y*image.w+max(l, end), y*image.w+r)
                end = r
    return dict(boxes=len(boxes), empty=empty, dark=image.ink.count(1), covered=covered)


def score_target(image, target, overlay):
    # Count actual dark pixels inside the *independent* target band. Neighboring
    # ink cannot rescue a misplaced rectangle; report bleed separately.
    bounds = [grid(image, box) for box in overlay]
    l, t, r, b = grid(image, target)
    xy = [(x, y) for y in range(t, b) for x in range(l, r) if image.ink[y*image.w+x]]
    hit = sum(any(u <= x < s and v <= y < e for u, v, s, e in bounds) for x, y in xy)
    all_hit = measure(image, overlay, 0)['covered'] if overlay else 0
    result = dict(ink=len(xy), hit=hit, overlay_ink=all_hit, recall=hit/len(xy) if xy else None,
                  precision=hit/all_hit if all_hit else 0, drift_px=None, delta_px=None)
    if xy:
        xs, ys = zip(*xy)
        ink_box = (min(xs), min(ys), max(xs)+1, max(ys)+1)
        result['ink_box_px'] = ink_box
        if overlay:
            span = (min(p[0] for p in overlay), min(p[1] for p in overlay),
                    max(p[2] for p in overlay), max(p[3] for p in overlay))
            dx = ((span[0]+span[2])*image.w-ink_box[0]-ink_box[2])/2
            dy = ((span[1]+span[3])*image.h-ink_box[1]-ink_box[3])/2
            result.update(drift_px=hypot(dx, dy), delta_px=(dx, dy))
    return result
