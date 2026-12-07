#!/usr/bin/env python3
"""Tier 0–3 PDF alignment gates; see pdf_alignment.md for usage and scope."""
import argparse
import hashlib
import json
import os
import platform
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unicodedata
from zipfile import ZipFile

from pdf_alignment_fixture import EM, make_fixture, targets
from pdf_alignment_pixels import decode, measure, pixel_delta, score_target

TESTS = Path(__file__).resolve().parent
WIN = os.name == 'nt'
GATES = dict(aspect=.015, empty=0, coverage=.97, target_recall=.85, target_precision=.80, axis_drift_em=.35)
EXTRACT = {'pdfium': 'pdf_text.lua:extract_pdfium', 'pdftotext': 'pdf_text.lua:extract_cli'}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def run(cmd, env=None, cwd=None, timeout=240):
    with subprocess.Popen(cmd, env=env, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          start_new_session=not WIN, creationflags=subprocess.CREATE_NO_WINDOW if WIN else 0) as proc:
        try:
            stdout, _ = proc.communicate(timeout=timeout)
        except BaseException:
            if WIN:
                subprocess.run(['taskkill.exe', '/PID', str(proc.pid), '/T', '/F'], capture_output=True, timeout=15)
            else:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            proc.kill()
            proc.communicate()
            raise
    return proc.returncode, stdout.decode('utf-8', errors='replace')


def owned_processes(root):
    """Check only positively identified test children; never match by name alone."""
    if WIN:
        cmd = ("$needle=$env:DOCLENS_ORACLE_ROOT; Get-CimInstance Win32_Process | "
               "Where-Object {$_.ProcessId -ne $PID -and $_.CommandLine -and "
               "($_.CommandLine.IndexOf($needle,[StringComparison]::OrdinalIgnoreCase) -ge 0 -or "
               "($_.ExecutablePath -and $_.ExecutablePath.StartsWith($needle,[StringComparison]::OrdinalIgnoreCase)))} | "
               "ForEach-Object { $_.ProcessId }")
        code, out = run(['powershell.exe', '-NoProfile', '-NonInteractive', '-Command', cmd],
                        dict(os.environ, DOCLENS_ORACLE_ROOT=str(root)), timeout=30)
        if code:
            raise RuntimeError('could not check for Windows children: ' + out)
        return [int(s) for s in out.split() if s.isdigit()]
    needle = b'DOCLENS_ORACLE_ROOT=' + os.fsencode(root)
    found = []
    for p in Path('/proc').glob('[0-9]*/environ'):
        try:
            if needle in p.read_bytes().split(b'\0'):
                found.append(int(p.parent.name))
        except (PermissionError, ProcessLookupError, FileNotFoundError):
            pass
    return found


def isolated_env(root, user, fonts):
    env = dict(os.environ, DOCLENS_ORACLE_ROOT=str(root), PRAGTICAL_USERDIR=str(user),
               DOCLENS_TEST_USERDIR=str(user), PYTHONDONTWRITEBYTECODE='1')
    for key in ('TMP', 'TEMP', 'TMPDIR', 'HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME'):
        target = root / ('tmp' if key in ('TMP', 'TEMP', 'TMPDIR') else key.lower())
        target.mkdir(exist_ok=True)
        env[key] = str(target)
    if fonts:
        # Similar font setup to linux_wsl.sh; no global fontconfig changes.
        from xml.sax.saxutils import escape
        directory = root / 'fonts'
        directory.mkdir()
        for name in ('simsun.ttc', 'simhei.ttf', 'msyh.ttc', 'msyhbd.ttc', 'times.ttf', 'arial.ttf',
                     'calibri.ttf', 'cambria.ttc', 'Deng.ttf', 'Dengb.ttf', 'simkai.ttf', 'simfang.ttf'):
            if (fonts / name).is_file():
                (directory / name).symlink_to(fonts / name)
        conf = root / 'fonts.conf'
        conf.write_text(f'<fontconfig><include>/etc/fonts/fonts.conf</include><dir>{escape(str(directory))}'
                        f'</dir><cachedir>{escape(str(root / "font-cache"))}</cachedir></fontconfig>', encoding='utf-8')
        env['FONTCONFIG_FILE'] = str(conf)
    return env


def portable_install(app, root):
    portable = root / 'portable'
    portable.mkdir()
    for name in (('pragtical.com', 'pragtical.exe', 'data', 'share') if WIN else ('pragtical', 'data')):
        src = app.parent / name
        if name == 'share' and not src.exists():
            continue
        if src.is_dir():
            shutil.copytree(src, portable / name, ignore=shutil.ignore_patterns('__pycache__'))
        else:
            shutil.copy2(src, portable / name)
    user = portable / 'user'
    shutil.copytree(TESTS.parent / 'plugins/doclens', user / 'plugins/doclens',
                    ignore=shutil.ignore_patterns('__pycache__'))
    return portable / ('pragtical.com' if WIN else 'pragtical'), user


def capture(app, user, env, root, path, label, pages, extractors, args, office=None):
    prefix = root / label
    job = dict(path=str(path), office=office, pages=pages, output=str(prefix), extractors=extractors,
               pdfium=str(args.pdfium) if args.pdfium else None, pdftotext=args.pdftotext)
    (user / 'alignment.json').write_text(json.dumps(job, ensure_ascii=False), encoding='utf-8')
    code, out = run([str(app), 'run', str(TESTS / 'pdf_alignment_dump.lua')], env, cwd=root, timeout=360)
    if code or 'PASS alignment capture' not in out or 'Error executing code' in out:
        raise RuntimeError(f'{label} capture failed (exit {code}):\n{out[-9000:]}')
    return json.loads(prefix.with_suffix('.json').read_text(encoding='utf-8'))


def relative_ratio(actual_w, actual_h, expected_w, expected_h):
    return abs((actual_w*expected_h)/(actual_h*expected_w)-1)


def geometry_site(renderer, stage):
    if renderer == 'winrt':
        return 'helpers/win_pdf_worker.ps1:' + ('Get-PdfPageSizes' if stage == 'metadata' else 'Render-PdfPageToFile')
    return 'exact_backend.lua:' + ('unix_inspect_pdf_sizes' if stage == 'metadata' else 'render_pages')


def analyze(report, capture_data, case, renderer, widths=None):
    meta = capture_data['metadata']
    synthetic = widths is not None
    for record in capture_data['records']:
        page = record['page']
        index = page-1
        rot = index*90 if synthetic else None
        size = meta['page_sizes'][index]
        mw, mh = size['w'], size['h']
        expected = ((300, 180) if index % 2 == 0 else (180, 300)) if synthetic else (mw, mh)
        factor = 4/3 if renderer == 'winrt' else 1  # WinRT Size is in 96-DPI DIPs
        expected_meta = tuple(n*factor for n in expected)
        for frame in record['frames']:
            zoom = frame['zoom']
            first, second = (Path(f'{frame["prefix"]}-{i}.png') for i in (1, 2))
            image = decode(first)
            diff = 0 if first.read_bytes() == second.read_bytes() else pixel_delta(image, decode(second))
            g = dict(metadata=[mw, mh], display=frame['display'], raster=[image.w, image.h], expected=expected,
                     meta_aspect=relative_ratio(mw, mh, *expected),
                     raster_aspect=relative_ratio(image.w, image.h, *expected),
                     display_aspect=relative_ratio(*frame['display'], *expected),
                     requested_width=frame.get('requested_width') or None, pixel_changes=diff,
                     pixel_difference=diff/(image.w*image.h) if diff is not None else None,
                     page_count=meta['page_count'])
            key = dict(case=case, renderer=renderer, page=page, zoom=zoom, rotation=rot)
            findings = []

            def flag(category, suspect, **evidence):
                findings.append(dict(category=category, suspect=suspect, evidence=evidence))

            if len(meta['page_sizes']) != meta['page_count'] or (synthetic and (meta['page_count'] != 4
                    or max(abs(mw-expected_meta[0])/expected_meta[0], abs(mh-expected_meta[1])/expected_meta[1]) >= GATES['aspect'])):
                flag('metadata-page-frame', geometry_site(renderer, 'metadata'), **g)
            base_size_wrong = synthetic and zoom == 1 and max(abs(image.w-2*expected[0]), abs(image.h-2*expected[1])) > 1
            if base_size_wrong or g['raster_aspect'] >= GATES['aspect'] or (g['requested_width'] and image.w != g['requested_width']):
                flag('raster-crop-or-scale', geometry_site(renderer, 'raster'), **g)
            if g['display_aspect'] >= GATES['aspect']:
                flag('display-aspect', 'view.lua:layout_exact_pages', **g)
            if diff != 0:
                flag('raster-nondeterministic', geometry_site(renderer, 'raster'), **g)
            metrics = {}
            for extractor, units in record['extract'].items():
                boxes = [(u['x0'], u['y0'], u['x1'], u['y1']) for u in units if 'x0' in u]
                ink = measure(image, boxes)
                ink.update(empty_rate=ink['empty']/ink['boxes'] if ink['boxes'] else None,
                           coverage=ink['covered']/ink['dark'] if ink['dark'] else None,
                           denominator='fixture-text' if synthetic else 'all-dark-ink-including-graphics')
                if not boxes or not ink['dark'] or (synthetic and (ink['empty'] > GATES['empty']
                        or ink['coverage'] < GATES['coverage'])):
                    flag('positioned-text-ink', EXTRACT[extractor], extractor=extractor, **ink)
                entry = dict(ink=ink, targets={})
                for query, band, _ in targets(widths, rot) if synthetic else ():
                    raw = frame['probes'][extractor][query]
                    axis = (rot//90) % 2
                    em_px = EM * (image.h if axis else image.w)/300
                    scores = {}
                    for kind in ('search', 'selection', 'drag'):
                        rects = raw[kind]
                        s = score_target(image, band, rects)
                        s['axis_drift_em'] = abs(s['delta_px'][axis])/em_px if s['delta_px'] is not None else None
                        scores[kind] = s
                        if not s['ink']:
                            flag('fixture-target-missing', geometry_site(renderer, 'raster'), extractor=extractor, query=query)
                            break
                        if kind == 'search' and raw['count'] != 1:
                            flag('text-match-count', EXTRACT[extractor], extractor=extractor, query=query, count=raw['count'])
                        if (s['recall'] < GATES['target_recall'] or s['precision'] < GATES['target_precision']
                                or s['axis_drift_em'] is None or s['axis_drift_em'] > GATES['axis_drift_em']
                                or (kind == 'drag' and raw['selected'] != query)):
                            suspect = ('exact_text_view.lua:hit' if kind == 'drag' and raw['selected'] != query else
                                       EXTRACT[extractor] if ink['empty'] or raw['count'] != 1 else
                                       'exact_text_view.lua:draw_page / cut_ratio')
                            flag('target-' + kind, suspect, extractor=extractor, query=query,
                                 count=raw['count'], selected=raw['selected'], **s)
                    entry['targets'][query] = dict(count=raw['count'], selected=raw['selected'],
                                                   navigation=raw.get('navigation'), scores=scores)
                metrics[extractor] = entry
            report['frames'].append(dict(**key, geometry=g, text=metrics, findings=findings))


def office_info(meta):
    anchors = []
    for a in meta.get('anchors') or []:
        title = ''.join(unicodedata.normalize('NFKC', a['text']).casefold().split())
        anchors.append(dict(id=digest(title.encode())[:16], page=a.get('page'), y_ratio=a.get('y_ratio'), level=a.get('level')))
    return dict(engine=meta['backend'], export_mode=meta.get('export_mode'), page_count=meta['page_count'],
                page_sizes=meta['page_sizes'], anchors=anchors)


def summarize(report):
    print('case,renderer,extractor,frames,empty%,ink%,targets,search-hit%,search-drift-max-px,drag-exact%,findings')
    groups = {}
    for f in report['frames']:
        for extractor, text in f['text'].items():
            groups.setdefault((f['case'], f['renderer'], extractor), []).append((f, text))
    for key, rows in groups.items():
        ink = [b['ink'] for _, b in rows]
        qs = [(q, t) for _, b in rows for q, t in b['targets'].items()]
        search = [t['scores']['search'] for _, t in qs]
        drift = [s['drift_px'] for s in search if s['drift_px'] is not None]
        findings = sum(1 for f, _ in rows for item in f['findings']
                       if item['evidence'].get('extractor', key[-1]) == key[-1])
        def pct(n, d):
            return f'{100*n/d:.3f}' if d else '-'
        print(','.join(map(str, (*key, len(rows), pct(sum(i['empty'] for i in ink), sum(i['boxes'] for i in ink)),
                                pct(sum(i['covered'] for i in ink), sum(i['dark'] for i in ink)), len(search),
                                pct(sum(s['hit'] for s in search), sum(s['ink'] for s in search)),
                                f'{max(drift):.3f}' if drift else '-', pct(sum(q == t['selected'] for q, t in qs), len(qs)), findings))))


def office_compare(first, second):
    if not first.get('office') or not second.get('office') or first['inputs']['docx'] != second['inputs']['docx']:
        raise ValueError('office comparison requires two reports from the same DOCX')
    def side(report):
        return dict(**report['office'], text_coverage=[dict(page=f['page'], renderer=f['renderer'],
                    extractors={k: v['ink'] for k, v in f['text'].items()}) for f in report['frames']
                    if f['case'] == 'office' and f['zoom'] == 1])
    a, b = side(first), side(second)
    a_map, b_map = ({x['id']: x for x in side['anchors']} for side in (a, b))
    return dict(left=a, right=b, shared_anchors=[dict(id=k, left=a_map[k], right=b_map[k]) for k in sorted(a_map.keys() & b_map.keys())],
                left_only=sorted(a_map.keys()-b_map.keys()), right_only=sorted(b_map.keys()-a_map.keys()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, help='existing Pragtical CLI executable')
    parser.add_argument('--font', type=Path, help='existing CJK TrueType font (e.g. simhei.ttf)')
    parser.add_argument('--pdfium', type=Path, help='explicit existing PDFium DLL/.so')
    parser.add_argument('--pdftotext', default=None, help='Poppler pdftotext executable (Linux default: PATH)')
    parser.add_argument('--office-fonts', type=Path, help='existing Windows font directory for WSL Office')
    parser.add_argument('--docx', type=Path, help='real DOCX, or ZIP containing it with --member')
    parser.add_argument('--member', help='exact DOCX member name in --docx ZIP')
    parser.add_argument('--office-pages', default='2,3,8')
    parser.add_argument('--compare-office', nargs=2, type=Path, metavar=('WORD_JSON', 'LO_JSON'))
    parser.add_argument('--json', type=Path, required=True, help='write structured report here (not in temp capture)')
    args = parser.parse_args()
    if args.compare_office:
        report = office_compare(*(json.loads(p.read_text(encoding='utf-8')) for p in args.compare_office))
        args.json.write_text(json.dumps(report, indent=2, ensure_ascii=False, sort_keys=True), encoding='utf-8')
        return 0
    if not (args.app and args.font and args.pdfium):
        parser.error('--app, --font and --pdfium are required for capture')
    if args.member and not args.docx:
        parser.error('--member requires --docx')
    args.pdfium = args.pdfium.resolve(strict=True)
    if not WIN:
        args.pdftotext = args.pdftotext or shutil.which('pdftotext')
        tools = {cmd: shutil.which(cmd) for cmd in ('pdftoppm', 'pdfinfo', 'mutool')}
        if not args.pdftotext or not all(tools.values()):
            parser.error('Linux capture requires Poppler and MuPDF CLI tools')
    extractors = ['pdfium'] + (['pdftotext'] if args.pdftotext else [])
    report = dict(schema=1, platform=platform.platform(), gates=GATES, frames=[], office=None, errors=[], cleanup={},
                  scripts={n: digest((TESTS / n).read_bytes()) for n in ('pdf_alignment_dump.lua', 'pdf_alignment_fixture.py',
                           'pdf_alignment_pixels.py', 'pdf_alignment_oracle.py')}, inputs={})
    with tempfile.TemporaryDirectory(prefix='doclens-alignment-') as temp:
        root = Path(temp)
        try:
            app, user = portable_install(args.app.resolve(strict=True), root)
            env = isolated_env(root, user, args.office_fonts)
            fixture = root / 'crop-rotations.pdf'
            font = args.font.read_bytes()
            widths = make_fixture(fixture, font)
            report['inputs'].update(font=digest(font), synthetic_pdf=digest(fixture.read_bytes()),
                                    app=digest(app.read_bytes()), pdfium=digest(args.pdfium.read_bytes()))
            # Pragtical's JSON preserves long decimal literals as tagged strings.
            specs = [dict(page=i, queries=[dict(text=t, points=[[round(v, 9) for v in p] for p in pts])
                                           for t, _, pts in targets(widths, (i-1)*90)]) for i in range(1, 5)]
            renderer = 'winrt' if WIN else 'poppler'
            modes = [(renderer, env)]
            if not WIN:
                path = root / 'only-mutool'
                path.mkdir()
                (path / 'mutool').symlink_to(tools['mutool'])
                modes.append(('mutool', dict(env, PATH=str(path))))
            docx = root / 'office-sample.docx'
            if args.docx:
                if args.member:
                    with ZipFile(args.docx) as archive:
                        data = archive.read(args.member)
                else:
                    data = args.docx.read_bytes()
                report['inputs']['docx'] = digest(data)
                docx.write_bytes(data)
            for name, mode_env in modes:
                try:
                    cap = capture(app, user, mode_env, root, fixture, 'crop-' + name, specs, extractors, args)
                    analyze(report, cap, 'fixture', name, widths)
                except Exception as exc:
                    report['errors'].append(f'{name} fixture: {exc}')
            if args.docx:
                pages = [dict(page=i, queries=[]) for i in sorted(set(map(int, args.office_pages.split(','))))]
                if not pages or pages[0]['page'] < 1:
                    raise ValueError('Office pages must be positive')
                rendered_pdf = root / 'office-rendered.pdf'
                for name, mode_env in modes:
                    try:
                        engine = ('word' if WIN else 'libreoffice') if name == renderer else None
                        cap = capture(app, user, mode_env, root, docx if engine else rendered_pdf, 'office-' + name,
                                      pages, extractors, args, engine)
                        if engine:
                            report['office'] = office_info(cap['metadata'])
                            if not WIN:
                                shutil.copyfile(cap['metadata']['pdf_path'], rendered_pdf)
                        analyze(report, cap, 'office', name)
                    except Exception as exc:
                        report['errors'].append(f'{name} office: {exc}')
        except Exception as exc:
            report['errors'].append(str(exc))
        finally:
            left = owned_processes(root)
            report['cleanup']['processes_found'] = left
            for pid in left:
                if WIN:
                    run(['taskkill.exe', '/PID', str(pid), '/T', '/F'], timeout=15)
                else:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            if left:
                report['errors'].append(f'owned processes failed to exit: {left}')
    report['cleanup']['temp_removed'] = not root.exists()
    report['findings'] = sum(len(f['findings']) for f in report['frames'])
    report['status'] = 'error' if report['errors'] else 'fail' if report['findings'] else 'pass'
    args.json.write_text(json.dumps(report, indent=2, ensure_ascii=False, sort_keys=True), encoding='utf-8')
    summarize(report)
    for error in report['errors']:
        print(error, file=sys.stderr)
    print(f'{report["status"]}: {report["findings"]} findings; {report["cleanup"]}; {args.json}')
    return {'pass': 0, 'fail': 1, 'error': 2}[report['status']]


if __name__ == '__main__':
    sys.exit(main())
