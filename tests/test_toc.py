"""TOC integration in a disposable portable Pragtical.
Windows: py -3.11 tests/test_toc.py PORTABLE SAMPLE.docx (requires pypdfium2).
Linux: tests/linux_wsl.sh supplies the private portable install, UNO and Poppler.
"""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unicodedata
from xml.etree import ElementTree as ET
from zipfile import ZipFile

WINDOWS = os.name == 'nt'
if WINDOWS:
    import pypdfium2

NS = {'w': 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'}
ERROR = re.compile(r'未定义书签|Bookmark not defined', re.I)


def norm(s):
    return re.sub(r'\s+', '', unicodedata.normalize('NFKC', s)).casefold()


def sample_titles(path):
    with ZipFile(path) as z:
        root = ET.fromstring(z.read('word/document.xml'))
    titles = []
    for paragraph in root.findall('.//w:p', NS):
        code = ''.join(t.text or '' for t in paragraph.findall('.//w:instrText', NS))
        if re.search(r'\bPAGEREF\s+_Toc\d+', code, re.I):
            parts = [t.text or '' for t in paragraph.findall('.//w:t', NS)]
            assert len(parts) >= 2 and parts[-1].strip().isdigit(), parts
            titles.append(norm(''.join(parts[:-1])))
    assert len(titles) == len(set(titles)) == 26, titles
    return titles


def export(portable, path, engine, result, *, stale=False, scroll=False, toc_first=False):
    env = dict(os.environ, PRAGTICAL_USERDIR=str(portable / 'user'), DOCLENS_TEST_USERDIR=str(portable / 'user'),
               DOCLENS_TOC_INPUT=str(path), DOCLENS_TOC_ENGINE=engine,
               DOCLENS_TOC_RESULT=str(result), DOCLENS_TOC_STALE='1' if stale else '0',
               DOCLENS_TOC_CHECK_SCROLL='1' if scroll else '0',
               DOCLENS_TOC_FIRST='1' if toc_first else '0')
    result.unlink(missing_ok=True)
    if not WINDOWS:
        env['DOCLENS_TOC_REQUIRE_UNO'] = '1'
    exe = 'pragtical.com' if WINDOWS else 'pragtical'
    subprocess.run([str(portable / exe), 'run', str(Path(__file__).resolve().with_suffix('.lua'))],
                   env=env, cwd=portable, check=True, timeout=170)
    return json.loads(result.read_text(encoding='utf-8-sig'))


def get_pages(meta):
    if not WINDOWS:
        text = subprocess.check_output(['pdftotext', '-layout', '-enc', 'UTF-8', meta['pdf_path'], '-'],
                                       encoding='utf-8', timeout=30)
        return [page.splitlines() for page in text.rstrip('\f').split('\f')]
    pages = []
    with pypdfium2.PdfDocument(meta['pdf_path']) as pdf:
        for page in pdf:
            with closing(page), closing(page.get_textpage()) as text:
                pages.append(text.get_text_bounded().splitlines())
    return pages


def verify_sample(meta, titles, toc_index=1):
    pages = get_pages(meta)
    checked = [pages[toc_index]] if WINDOWS else pages
    broken = sum(len(ERROR.findall(line)) for page in checked for line in page)
    assert not broken, f'page {toc_index + 1} contains {broken} broken TOC references'
    toc, toc_end = {}, 0
    for i, line in enumerate(pages[toc_index]):
        row = re.match(r'(.+?)\.{2,}\s*(\d+)\s*$', line)
        if row and norm(row[1]) in titles:
            title = norm(row[1]); assert title not in toc
            toc[title] = int(row[2]); toc_end = i + 1
    assert list(toc) == titles, f'expected all TOC titles in order, got {len(toc)}'
    physical, printed = {}, {}
    for i, lines in enumerate(pages[toc_index:], toc_index + 1):
        # The sample has a numeric running page label. Some headings are already
        # on page 2, *after* the TOC; ignore only the TOC region, not the whole page.
        label = next((int(s) for s in lines if s.strip().isdigit()), None)
        for line in lines[toc_end if i == toc_index + 1 else 0:]:
            title = norm(line)
            if title in titles:
                assert title not in physical, (title, i)
                physical[title] = i
                printed[title] = label
    assert printed == toc, [(t, toc[t], printed.get(t)) for t in titles if toc[t] != printed.get(t)]
    assert meta['schema_version'] == 3, meta['schema_version']
    anchors = {norm(a['text']): a for a in meta['anchors']}
    assert all(t in anchors and anchors[t]['page'] == physical[t] and 0 <= anchors[t]['y_ratio'] <= 1
               for t in titles), f'bad anchors ({len(anchors)})'
    return len(toc), len(anchors), len(pages)


def remove_sample_cover(source, destination):
    """Remove the first physical section without rewriting OOXML names/prefixes."""
    with ZipFile(source) as old, ZipFile(destination, 'w') as new:
        doc = old.read('word/document.xml')
        body = re.search(rb'<w:body(?:\s[^>]*)?>', doc)
        cover = re.search(rb'</w:sectPr>\s*</w:pPr>\s*</w:p>', doc[body.end():]) if body else None
        assert body and cover, 'expected section-ending cover paragraph'
        doc = doc[:body.end()] + doc[body.end() + cover.end():]
        for member in old.infolist():
            new.writestr(member, doc if member.filename == 'word/document.xml' else old.read(member))


def make_standard(path, soffice):
    w = NS['w']
    rel = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships/'
    rels = 'http://schemas.openxmlformats.org/package/2006/relationships'
    types = 'application/vnd.openxmlformats-officedocument.wordprocessingml.'
    def field(kind):
        return f'<w:r><w:fldChar w:fldCharType="{kind}"/></w:r>'
    def code(text):
        return f'<w:r><w:instrText xml:space="preserve"> {text} </w:instrText></w:r>'
    def run(text):
        return f'<w:r><w:t>{text}</w:t></w:r>'
    toc = '<w:p>' + run('Contents') + '</w:p><w:p>' + field('begin') + code(r'TOC \o "1-2" \h') + field('separate') + '</w:p>'
    body, styles = '', ''
    for level, title in enumerate(('Top Level Heading', 'Nested Heading'), 1):
        name = f'_Toc123{level}'
        toc += (f'<w:p><w:pPr><w:pStyle w:val="TOC{level}"/></w:pPr><w:hyperlink w:anchor="{name}">'
                + run(title) + '<w:r><w:tab/></w:r>' + field('begin') + code(fr'PAGEREF {name} \h')
                + field('separate') + run(str(level + 1)) + field('end') + '</w:hyperlink></w:p>')
        body += (f'<w:p><w:pPr><w:pStyle w:val="Heading{level}"/><w:pageBreakBefore/></w:pPr>'
                 f'<w:bookmarkStart w:id="{level}" w:name="{name}"/>' + run(title)
                 + f'<w:bookmarkEnd w:id="{level}"/></w:p>')
        styles += (f'<w:style w:type="paragraph" w:styleId="Heading{level}"><w:name w:val="heading {level}"/>'
                   f'<w:pPr><w:outlineLvl w:val="{level - 1}"/></w:pPr></w:style>'
                   f'<w:style w:type="paragraph" w:styleId="TOC{level}"><w:name w:val="toc {level}"/>'
                   '<w:pPr><w:tabs><w:tab w:val="right" w:leader="dot" w:pos="9000"/></w:tabs></w:pPr></w:style>')
    toc += '<w:p>' + field('end') + '</w:p>'
    with ZipFile(path, 'w') as z:
        z.writestr('[Content_Types].xml', '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                   '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                   f'<Override PartName="/word/document.xml" ContentType="{types}document.main+xml"/>'
                   f'<Override PartName="/word/styles.xml" ContentType="{types}styles+xml"/></Types>')
        z.writestr('_rels/.rels', f'<Relationships xmlns="{rels}"><Relationship Id="rId1" '
                   f'Type="{rel}officeDocument" Target="word/document.xml"/></Relationships>')
        z.writestr('word/_rels/document.xml.rels', f'<Relationships xmlns="{rels}"><Relationship Id="rId1" '
                   f'Type="{rel}styles" Target="styles.xml"/></Relationships>')
        z.writestr('word/styles.xml', f'<w:styles xmlns:w="{w}">{styles}</w:styles>')
        z.writestr('word/document.xml', f'<w:document xmlns:w="{w}"><w:body>{toc}{body}<w:sectPr/>'
                   '</w:body></w:document>')
    # Genuine Word 97 binary fixture, not a DOCX with a renamed suffix.
    with tempfile.TemporaryDirectory(prefix='dl_fixture_', dir=None if WINDOWS else path.parent) as profile:
        subprocess.run([str(soffice), '-env:UserInstallation=' + Path(profile).as_uri(), '--headless',
                        '--norestore', '--convert-to', 'doc:MS Word 97', '--outdir', str(path.parent), str(path)],
                       check=True, timeout=45)
    assert path.with_suffix('.doc').read_bytes()[:8] == bytes.fromhex('D0CF11E0A1B11AE1')


def verify_standard(meta):
    pages = get_pages(meta)
    assert len(pages) == 3, len(pages)
    anchors = {a['text']: (a['level'], a['page']) for a in meta['anchors']}
    for level, title in enumerate(('Top Level Heading', 'Nested Heading'), 1):
        page = level + 1
        assert any(re.fullmatch(rf'\s*{title}\s*[. ]+\s*{page}\s*', line) for line in pages[0]), pages[0]
        assert title in (line.strip() for line in pages[page - 1])
        assert anchors.get(title) == (level, page), anchors
    assert not any(ERROR.search(line) for page in pages for line in page)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('portable', type=Path)
    parser.add_argument('sample', type=Path)
    default_lo = (shutil.which('soffice.exe') or r'D:\LibreOffice\program\soffice.exe') if WINDOWS else shutil.which('soffice')
    parser.add_argument('--soffice', default=default_lo, type=Path)
    args = parser.parse_args()
    portable, source = args.portable.resolve(), args.sample.resolve()
    assert any(p.startswith('doclens-') for p in portable.parts), 'Use a doclens-* disposable portable directory'
    if WINDOWS:
        install = (Path(os.environ['LOCALAPPDATA']) / 'Programs' / 'Pragtical').resolve()
        assert portable != install and install not in portable.parents
    else:
        assert portable.is_relative_to('/tmp') and source.is_relative_to('/tmp'), 'use a private copy in /tmp'
    assert args.soffice, 'LibreOffice (soffice) is required'
    original = hashlib.sha256(source.read_bytes()).hexdigest()
    titles = sample_titles(source)
    failures = []
    with tempfile.TemporaryDirectory(prefix='toc-', dir=portable / 'user') as tmp:
        make_standard(Path(tmp) / 'standard.docx', args.soffice)
        for engine in (('word', 'libreoffice') if WINDOWS else ('libreoffice',)):
            path = Path(tmp) / f'{engine}-sample.docx'
            shutil.copyfile(source, path)
            try:
                meta = export(portable, path, engine, Path(tmp) / f'{engine}.json', scroll=True)
                rows, anchors, pages = verify_sample(meta, titles)
                if not WINDOWS:
                    assert (rows, anchors, pages) == (26, 26, 19), (rows, anchors, pages)
                assert hashlib.sha256(path.read_bytes()).hexdigest() == original
                print(f'PASS {engine}: page 2: 0 undefined bookmarks; {rows}/{rows} labels; '
                      f'{rows} verified anchors ({anchors} total); {pages} pages', flush=True)
                if engine == 'word':
                    verify_sample(export(portable, path, engine, Path(tmp) / 'v3.json', stale=True), titles)
                    print('PASS v2 cache rejected, v3 regenerated without force', flush=True)
                if not WINDOWS:
                    verify_sample(export(portable, path, engine, Path(tmp) / 'migrated.json', stale=True), titles)
                    print('PASS old Linux v3 cache without layout marker was regenerated', flush=True)
                first = Path(tmp) / f'{engine}-toc-first.docx'
                remove_sample_cover(source, first)
                before = first.read_bytes()
                first_meta = export(portable, first, engine, Path(tmp) / 'first.json', toc_first=True)
                rows, anchors, pages = verify_sample(first_meta, titles, toc_index=0)
                assert (rows, anchors, pages) == (26, 26, 18), (rows, anchors, pages)
                assert first.read_bytes() == before
                if engine == 'word':
                    assert first_meta.get('tested_repaired_preview'), 'TOC-first must not use the detached-cover preview'
                print(f'PASS {engine}: TOC-first sample, 0 undefined bookmarks, 26/26 anchors, 18 pages', flush=True)
                for ext in ('docx', 'doc'):
                    path = Path(tmp) / f'standard.{ext}'
                    before = path.read_bytes()
                    verify_standard(export(portable, path, engine, Path(tmp) / 'standard.json'))
                    assert path.read_bytes() == before
                    print(f'PASS {engine}: standard .{ext} TOC, source bytes and both heading levels preserved', flush=True)
            except (AssertionError, KeyError, subprocess.SubprocessError) as exc:
                failures.append(engine)
                print(f'FAIL {engine}: {exc}', file=sys.stderr, flush=True)
    assert hashlib.sha256(source.read_bytes()).hexdigest() == original
    return bool(failures)


if __name__ == '__main__':
    sys.exit(main())
