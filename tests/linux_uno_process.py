"""Exercise UNO cancellation and timeout with a private, catchable process tree."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time


FAKE_OFFICE = """\
import os, signal, subprocess, sys, time
from pathlib import Path
ready = Path(os.environ['TEST_TREE'])
child = None
if os.environ['TEST_MODE'] == 'timeout':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
else:
    child = subprocess.Popen([sys.executable, '-I', '-c', 'import time; time.sleep(90)'])
    def stop(*_):
        child.wait(timeout=2)
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, stop)
ready.write_text(f'{os.getpid()} {child.pid if child else 0}')
time.sleep(90)
"""


def check(helper, root, mode):
    work = root / mode
    work.mkdir()
    office = work / 'fake_soffice'
    office.write_text(f'#!{sys.executable}\n{FAKE_OFFICE}')
    office.chmod(0o700)
    ready = work / 'tree.txt'
    cancel = work / 'cancel'
    env = dict(os.environ, TEST_TREE=str(ready), TEST_MODE=mode)
    command = [sys.executable, '-I', str(helper), str(office), str(work / 'source.docx'),
               str(work / 'output.pdf'), (work / 'profile').as_uri(), str(work / 'anchors.json'),
               str(cancel), '1.75' if mode == 'timeout' else '8']
    with subprocess.Popen(command, env=env, stderr=subprocess.PIPE) as runner:
        pgid = child = None

        def still_owned(pid):
            if not pid:
                return False
            try:
                env_bytes = Path(f'/proc/{pid}/environ').read_bytes().split(b'\0')
                return os.fsencode(f'TEST_TREE={ready}') in env_bytes and os.getpgid(pid) == pgid
            except (FileNotFoundError, ProcessLookupError):
                return False
        try:
            deadline = time.monotonic() + 4
            while not ready.exists() and runner.poll() is None and time.monotonic() < deadline:
                time.sleep(.025)
            assert ready.exists(), 'private Office launcher was not started'
            pgid, child = map(int, ready.read_text().split())
            assert os.getpgid(pgid) == pgid and pgid != os.getpgid(os.getpid())
            if child:
                assert os.getpgid(child) == pgid
                cancel.touch()
            _, error = runner.communicate(timeout=8)
            assert runner.returncode != 0 and not (work / 'output.pdf').exists(), error
            for pid in (pgid, child):
                if pid:
                    assert not Path(f'/proc/{pid}').exists(), f'{mode} left process {pid}'
            print(f'PASS UNO {mode}: owned process group reaped')
        finally:
            # Red-test cleanup targets only the fixture-created group, even
            # if the exporter has already exited leaving a descendant behind.
            if pgid and pgid != os.getpgid(os.getpid()) and (still_owned(pgid) or still_owned(child)):
                try:
                    os.killpg(pgid, signal.SIGTERM)
                    time.sleep(.1)
                    if still_owned(pgid) or still_owned(child):
                        os.killpg(pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            if runner.poll() is None:
                runner.kill()


if __name__ == '__main__':
    assert sys.platform == 'linux' and sys.flags.isolated and sys.argv[1].startswith('/tmp/doclens-wsl-test-')
    helper = Path(sys.argv[2]).resolve()
    with tempfile.TemporaryDirectory(prefix='uno-process-', dir=sys.argv[1]) as root:
        for mode in ('cancel', 'timeout'):
            check(helper, Path(root), mode)
