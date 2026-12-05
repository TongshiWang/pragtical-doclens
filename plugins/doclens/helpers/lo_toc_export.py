"""Private LibreOffice/UNO Word-to-PDF export (Windows and POSIX).

LibreOffice imports Word TOCs as indexes with cached text, not PAGEREF
fields. For a missing internal bookmark, restore the link target and replace
just its cached page number with a native reference field. Never refresh an
entire index: doing so can discard manually styled entries.
"""
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import threading
import time
import unicodedata
from uuid import uuid4


TOC_LINK = re.compile(r'#(_Toc[a-z0-9_]+)', re.I)
PAGE_RESULT = re.compile(r'[0-9]+|[ivxlcdm]+|[^\r\n]*?(?:未定义书签|Bookmark not defined)[^\r\n]*', re.I)


def uno_items(collection):
    enumeration = collection.createEnumeration()
    while enumeration.hasMoreElements():
        yield enumeration.nextElement()


def normalize(text):
    text = unicodedata.normalize('NFKC', text)
    text = ''.join(' ' if c.isspace() or unicodedata.category(c) in ('Cc', 'Cf') else c for c in text)
    return ' '.join(text.split()).casefold()


def body_and_indexes(doc):
    indexes = [doc.DocumentIndexes.getByIndex(i) for i in range(doc.DocumentIndexes.Count)]
    indexes = [idx for idx in indexes if idx.supportsService('com.sun.star.text.ContentIndex')]
    text = doc.Text
    bounds = [(idx.Anchor.Start, idx.Anchor.End) for idx in indexes]
    paragraphs = []
    for n, para in enumerate(uno_items(text)):
        if n == 10000:
            # Don't claim uniqueness from a partial scan.
            return [], []
        if not para.supportsService('com.sun.star.text.Paragraph'):
            continue
        # UNO returns +1 when the first range is *before* the second range.
        if any(text.compareRegionStarts(para.Start, start) <= 0 and
               text.compareRegionStarts(para.Start, end) > 0 for start, end in bounds):
            continue
        paragraphs.append(para)
    return paragraphs, indexes


def find_entries(doc, indexes):
    entries = defaultdict(list)
    for index in indexes:
        for row in uno_items(index.Anchor):
            if not row.supportsService('com.sun.star.text.Paragraph'):
                continue
            title, tab, old_result = row.String.rpartition('\t')
            if not tab or not title.strip() or not PAGE_RESULT.fullmatch(old_result.strip()):
                continue
            # The title and/or page number must actually link to the bookmark.
            links = {m[1] for part in uno_items(row)
                     if (m := TOC_LINK.fullmatch(getattr(part, 'HyperLinkURL', '') or ''))}
            if len(links) != 1:
                continue
            name = links.pop()
            if doc.Bookmarks.hasByName(name):
                continue
            style = re.fullmatch(r'Contents ([1-9])', row.ParaStyleName)
            entries[name].append((index, row, normalize(title), old_result, int(style[1]) if style else 1))
    return entries


def restore_refs(doc, paragraphs, indexes, uno):
    if not indexes or doc.RecordChanges:
        return {}
    entries = find_entries(doc, indexes)
    if not entries:
        return {}
    lookup = {row[2]: [] for rows in entries.values() for row in rows}
    for i, para in enumerate(paragraphs):
        title = normalize(para.String)
        if title in lookup:
            lookup[title].append(i)
    recovered, protections = {}, {}
    try:
        for name, rows in entries.items():
            title = rows[0][2]
            if len(lookup[title]) != 1 or any(r[2] != title for r in rows):
                continue
            i = lookup[title][0]
            target = paragraphs[i]
            bookmark = doc.createInstance('com.sun.star.text.Bookmark')
            bookmark.Name = name
            target.Text.insertTextContent(target.Start, bookmark, False)
            for index, row, _, old_result, level in rows:
                # Temporarily unlock only the affected index in memory.
                index_name = index.Name
                if index_name not in protections:
                    protections[index_name] = (index, index.IsProtected)
                    index.IsProtected = False
                suffix = row.Text.createTextCursorByRange(row.End)
                if not suffix.goLeft(len(old_result.encode('utf-16-le')) // 2, True):
                    raise RuntimeError('Could not select a TOC page result')
                field = doc.createInstance('com.sun.star.text.TextField.GetReference')
                field.ReferenceFieldSource = uno.getConstantByName('com.sun.star.text.ReferenceFieldSource.BOOKMARK')
                field.ReferenceFieldPart = uno.getConstantByName('com.sun.star.text.ReferenceFieldPart.PAGE_DESC')
                field.SourceName = name
                suffix.Text.insertTextContent(suffix, field, True)
                # This is a targeted refresh; PDF export completes pagination.
                field.update()
                recovered[i] = level
    finally:
        for index, protected in protections.values():
            index.IsProtected = protected
    return recovered


def get_anchors(doc, paragraphs, recovered):
    standard = [(i, p.OutlineLevel) for i, p in enumerate(paragraphs) if 1 <= p.OutlineLevel <= 9]
    targets = standard or sorted(recovered.items())
    cursor = doc.CurrentController.ViewCursor
    anchors = []
    for i, level in targets[:200]:
        para = paragraphs[i]
        text = re.sub(r'[\x00-\x1f]+', ' ', para.String).strip()[:120]
        if not text:
            continue
        cursor.gotoRange(para.Start, False)
        page = cursor.getPage()
        style = doc.StyleFamilies.getByName('PageStyles').getByName(cursor.PageStyleName)
        y = cursor.Position.Y
        cursor.jumpToStartOfPage()
        ratio = (y - cursor.Position.Y + style.TopMargin) / max(1, style.Height)
        anchors.append(dict(level=level, text=text, page=page, y_ratio=round(min(1, max(0, ratio)), 4)))
    return anchors


def stop_posix_group(office):
    """The private session can outlive its soffice launcher."""
    try:
        os.killpg(office.pid, signal.SIGTERM)
    except ProcessLookupError:
        office.wait(timeout=2)
        return
    deadline = time.monotonic() + 1
    while True:
        office.poll()
        try:
            os.killpg(office.pid, 0)
        except ProcessLookupError:
            break
        if time.monotonic() >= deadline:
            try:
                os.killpg(office.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            break
        time.sleep(.025)
    office.wait(timeout=2)


def main(soffice, source, output, profile_uri, metadata, cancel_file=None, timeout='40'):
    # -I ignores inherited PYTHONPATH/user site-packages. On Debian/Ubuntu,
    # distro python3-uno is on the system sys.path even in isolated mode.
    if not sys.flags.isolated:
        raise RuntimeError('UNO exporter must run with python -I')
    is_windows = os.name == 'nt'
    program = Path(soffice).parent if is_windows else Path(soffice).resolve().parent
    if is_windows:
        sys.path.insert(0, str(program))
    elif (program / 'uno.py').is_file() or (program / 'pyuno.so').is_file():
        # Standalone LibreOffice builds may ship a matching Python and UNO.
        sys.path.append(str(program))
    import uno
    from com.sun.star.beans import PropertyValue
    from com.sun.star.connection import NoConnectException

    def prop(name, value):
        p = PropertyValue()
        p.Name, p.Value = name, value
        return p

    pipe = 'pipe,name=doclens' + uuid4().hex
    cancelled, done = threading.Event(), threading.Event()
    cancel_path = Path(cancel_file) if cancel_file else None
    owner = os.getppid()
    if not is_windows:
        # The watcher can also interrupt a blocking UNO call by closing its peer.
        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, lambda *_: cancelled.set())
        if cancel_path and cancel_path.exists():
            raise RuntimeError('UNO export cancelled')
    office = subprocess.Popen([soffice, f'-env:UserInstallation={profile_uri}', '--headless',
                               '--norestore', '--nofirststartwizard',
                               f'--accept={pipe};urp;StarOffice.ServiceManager'],
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              start_new_session=not is_windows)
    watcher = None
    if not is_windows:
        watch_deadline = time.monotonic() + max(.001, float(timeout))

        def watch():
            while not done.wait(.05):
                if (cancelled.is_set() or os.getppid() != owner or time.monotonic() >= watch_deadline
                        or (cancel_path and cancel_path.exists())):
                    cancelled.set()
                    stop_posix_group(office)
                    break

        watcher = threading.Thread(target=watch, name='doclens-office-watch')
        watcher.start()
    desktop = doc = None
    try:
        context = uno.getComponentContext()
        resolver = context.ServiceManager.createInstanceWithContext('com.sun.star.bridge.UnoUrlResolver', context)
        # A fresh private profile can take longer than 12 seconds to initialize
        # on Windows. Keep polling without delaying fast starts; the caller
        # still caps the entire export (including startup) at 45 seconds.
        deadline = time.monotonic() + 30
        while True:
            try:
                remote = resolver.resolve(f'uno:{pipe};urp;StarOffice.ComponentContext')
                break
            except NoConnectException:
                if cancelled.is_set() or office.poll() is not None or time.monotonic() >= deadline:
                    raise
                time.sleep(.1)
        desktop = remote.ServiceManager.createInstanceWithContext('com.sun.star.frame.Desktop', remote)
        doc = desktop.loadComponentFromURL(Path(source).as_uri(), '_blank', 0,
                                           (prop('Hidden', True), prop('ReadOnly', True),
                                            prop('MacroExecutionMode', 0), prop('UpdateDocMode', 0)))
        if not doc or not doc.supportsService('com.sun.star.text.TextDocument'):
            raise RuntimeError('LibreOffice did not open a Writer document')
        paragraphs, indexes = body_and_indexes(doc)
        recovered = restore_refs(doc, paragraphs, indexes, uno)
        doc.storeToURL(Path(output).as_uri(), (prop('FilterName', 'writer_pdf_Export'), prop('Overwrite', True)))
        try:
            anchors = get_anchors(doc, paragraphs, recovered)
        except Exception:
            # Anchor geometry is optional; keep the successfully exported PDF.
            anchors = []
        Path(metadata).write_text(json.dumps({'anchors': anchors}, ensure_ascii=False), encoding='utf-8')
    finally:
        try:
            if doc:
                doc.close(True)
        finally:
            try:
                if desktop:
                    desktop.terminate()
            finally:
                if is_windows:
                    try:
                        office.wait(timeout=4)
                    except subprocess.TimeoutExpired:
                        subprocess.run(['taskkill.exe', '/PID', str(office.pid), '/T', '/F'],
                                       capture_output=True, timeout=5, check=False)
                        office.wait(timeout=4)
                else:
                    done.set()
                    watcher.join()
                    if not cancelled.is_set():
                        stop_posix_group(office)
    if cancelled.is_set():
        raise RuntimeError('UNO export cancelled or timed out')


if __name__ == '__main__':
    main(*sys.argv[1:])
