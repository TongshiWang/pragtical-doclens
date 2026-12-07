"""Deterministic test PDF and independent display coordinates, no bundled font."""
import struct
import zlib

CROP = (60, 40, 360, 220)
EM = 20
# Marginal anchors differentiate an origin offset from an axis flip. OUTSIDE
# is intentionally wholly outside the CropBox (it must not appear on screen).
LINES = ((64, 198, 'NW', ('NW',)), (327, 198, 'NE', ('NE',)),
         (83, 157, 'API接口v2.0测试', ('API', '接口', 'v2.0', '测试')),
         (87, 105, '2.1 系统架构设计(v2)', ('系统', '架构', '设计', '(v2)')),
         (64, 49, 'SW', ('SW',)), (325, 49, 'SE', ('SE',)))


def font_metrics(font, chars):
    """Read BMP format-4 cmap and hmtx from an existing TrueType font."""
    def words(fmt, offset):
        return struct.unpack_from('>' + fmt, font, offset)

    if font[:4] != b'\0\1\0\0':
        raise ValueError('fixture requires a standalone TrueType (.ttf) font')
    tables = {}
    for i in range(words('H', 4)[0]):
        tag, _, offset, _ = words('4sIII', 12 + 16 * i)
        tables[tag] = offset
    cmap = tables[b'cmap']
    sub = next((cmap + offset for platform, encoding, offset in
                (words('HHI', cmap + 4 + 8 * i) for i in range(words('H', cmap + 2)[0]))
                if (platform == 0 or (platform, encoding) == (3, 1))
                and words('H', cmap + offset)[0] == 4), None)
    if sub is None:
        raise ValueError('font has no Unicode BMP cmap')
    count = words('H', sub + 6)[0] // 2
    ends = sub + 14
    starts = ends + 2 * count + 2
    deltas = starts + 2 * count
    ranges = deltas + 2 * count
    units = words('H', tables[b'head'] + 18)[0]
    n_metrics = words('H', tables[b'hhea'] + 34)[0]
    glyphs, widths = {}, {}
    for char in chars:
        code = ord(char)
        for k in range(count):
            if words('H', starts + 2*k)[0] <= code <= words('H', ends + 2*k)[0]:
                delta = words('h', deltas + 2*k)[0]
                entry = ranges + 2*k
                offset = words('H', entry)[0]
                glyph = ((code + delta) & 65535) if not offset else 0
                if offset:
                    raw = words('H', entry + offset + 2*(code - words('H', starts + 2*k)[0]))[0]
                    glyph = (raw + delta) & 65535 if raw else 0
                if glyph:
                    glyphs[char] = glyph
                    widths[char] = round(words('H', tables[b'hmtx'] + 4*min(n_metrics-1, glyph))[0] * 1000 / units)
                    break
        if char not in glyphs:
            raise ValueError(f'fixture font has no glyph for {char!r}')
    return glyphs, widths


def make_fixture(path, font):
    outside = 'OUTSIDE'
    chars = sorted(set(outside + ''.join(row[2] for row in LINES)))
    glyphs, widths = font_metrics(font, chars)
    if min(widths[c] for c in '接口测试') < 1.6 * max(widths[c] for c in 'APIv2.0'):
        raise ValueError('fixture font lacks distinct narrow and wide advances')
    codes = {c: i for i, c in enumerate(chars, 1)}

    def stream(data, attrs=''):
        return f'<< /Length {len(data)} {attrs} >>\nstream\n'.encode() + data + b'\nendstream'

    def text(x, y, s):
        return f'BT /F {EM} Tf 1 0 0 1 {x} {y} Tm <{"".join(f"{codes[c]:04X}" for c in s)}> Tj ET\n'

    cmap = ('/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n'
            '/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n'
            '/CMapName /OracleUnicode def /CMapType 2 def\n'
            '1 begincodespacerange <0000> <FFFF> endcodespacerange\n'
            f'{len(chars)} beginbfchar\n' + ''.join(f'<{codes[c]:04X}> <{ord(c):04X}>\n' for c in chars) +
            'endbfchar endcmap CMapName currentdict /CMap defineresource pop end end\n')
    objects = [b'<< /Type /Catalog /Pages 2 0 R >>',
               b'<< /Type /Pages /Count 4 /Kids [10 0 R 11 0 R 12 0 R 13 0 R] >>',
               b'<< /Type /Font /Subtype /Type0 /BaseFont /OracleFont /Encoding /Identity-H /DescendantFonts [4 0 R] /ToUnicode 8 0 R >>',
               (f'<< /Type /Font /Subtype /CIDFontType2 /BaseFont /OracleFont /CIDSystemInfo '
                f'<< /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor 5 0 R '
                f'/CIDToGIDMap 7 0 R /W [1 [{" ".join(str(widths[c]) for c in chars)}]] >>').encode(),
               b'<< /Type /FontDescriptor /FontName /OracleFont /Flags 4 /FontBBox [-1000 -1000 2000 2000] /ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 800 /StemV 80 /FontFile2 6 0 R >>',
               stream(zlib.compress(font), f'/Length1 {len(font)} /Filter /FlateDecode'),
               stream(struct.pack(f'>{len(chars)+1}H', 0, *(glyphs[c] for c in chars))),
               stream(cmap.encode()),
               stream((''.join(text(x, y, s) for x, y, s, _ in LINES) + text(90, 245, outside)).encode())]
    for rotate in (0, 90, 180, 270):
        objects.append((f'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 420 280] /CropBox [60 40 360 220] '
                        f'/Rotate {rotate} /Resources << /Font << /F 3 0 R >> >> /Contents 9 0 R >>').encode())
    pdf = bytearray(b'%PDF-1.4\n%\xff\xff\xff\xff\n')
    offsets = []
    for index, obj in enumerate(objects, 1):
        offsets.append(len(pdf))
        pdf += f'{index} 0 obj\n'.encode() + obj + b'\nendobj\n'
    start = len(pdf)
    pdf += f'xref\n0 {len(objects)+1}\n0000000000 65535 f \n'.encode()
    pdf += ''.join(f'{offset:010d} 00000 n \n' for offset in offsets).encode()
    pdf += f'trailer\n<< /Size {len(objects)+1} /Root 1 0 R >>\nstartxref\n{start}\n%%EOF\n'.encode()
    path.write_bytes(pdf)
    return widths


def project(x, y, rotation):
    """PDF user coordinates -> independent CropBox/display coordinates."""
    u, v = (x-CROP[0])/300, (CROP[3]-y)/180
    return ((u, v), (1-v, u), (1-u, 1-v), (v, 1-u))[rotation//90]


def targets(widths, rotation):
    """Fixture advance bands, independent of the extracted boxes or highlights."""
    for x, y, text, queries in LINES:
        advance = [x]
        for c in text:
            advance.append(advance[-1] + widths[c]*EM/1000)
        for query in queries:
            i = text.index(query)
            a, b = advance[i], advance[i+len(query)]
            # Adjacent glyphs share advance edges; perpendicular bounds isolate
            # this line. Use pixel centers when sampling these half-open bands.
            p, q = project(a, y-4, rotation), project(b, y+20, rotation)
            start = project(a + .16*(advance[i+1]-a), y+7, rotation)
            stop = project(b - .16*(b-advance[i+len(query)-1]), y+7, rotation)
            yield query, (*map(min, zip(p, q)), *map(max, zip(p, q))), (start, stop)
