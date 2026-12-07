import struct
import tempfile
import unittest
import zlib
from pathlib import Path

from pdf_alignment_pixels import decode, measure, pixel_delta, score_target


def png(path, rows):
    def chunk(tag, data):
        return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data))
    path.write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 4, 2, 8, 0, 0, 0, 0))
                     + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b''))


class Pixels(unittest.TestCase):
    def test_overlap_does_not_double_count_and_wrong_word_does_not_hit(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'page.png'
            # Filter Sub, then Up. Dark pixels (0,0) and (3,0), zero in row 2.
            png(path, b'\x01\x00\xff\x00\x01\x02\xff\x00\x00\xff')
            image = decode(path)
            left = (0, 0, .25, .5)
            right = (.75, 0, 1, .5)
            self.assertEqual(measure(image, [left, left], 0), {'boxes': 2, 'empty': 0, 'dark': 2, 'covered': 1})
            self.assertEqual(score_target(image, left, [right])['recall'], 0)
            self.assertEqual(score_target(image, left, [left, right])['precision'], .5)
            self.assertEqual(pixel_delta(image, decode(path)), 0)
            png(path, b'\0\xff\xff\xff\0\0\xff\xff\xff\xff')
            self.assertEqual(pixel_delta(image, decode(path)), 1)


if __name__ == '__main__':
    unittest.main()
