# SPDX-License-Identifier: GPL-3.0-or-later
"""setup.py without AMD's file, without a download and without the graphics chip: small stand-ins take the place of the converter, the tests and curl.
/usr/bin/python3 -I -B tools/macos/redstone/tests/test_setup.py"""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HERE))
import amd                                                           # noqa: E402
import setup                                                         # noqa: E402

# As convert.py behaves: code 5 for a spirv-cross that does not fit, 1 for a wrong file, the checks of --check. The version is a file beside it.
CONVERT = r'''
import json, sys
from pathlib import Path
a = sys.argv[1:]
version = (Path(__file__).parent/'version').read_text()
def said(code, why=''):
    print(json.dumps({'ok': not code, 'why': why}))
    sys.exit(code)
if a[0] == '--check':
    f = Path(a[1])
    d = json.loads((f/'redstone.json').read_text())
    if not all((f/n).is_file() for n in d['files']):
        said(4, 'a file is missing')
    said(0) if d['made_by'] == version else said(3, 'made by another version')
o = dict(zip(a[::2], a[1::2]))
if 'good tool' not in Path(o['--spirv-cross']).read_text():
    said(5, 'writes another text')
if '--from' in o:
    if not (Path(o['--from'])/'amd/model.bin').is_file() or (Path(o['--from'])/'amd/model.bin').read_text() != 'model':
        said(1, 'the model is not the expected one')
to = Path(o['--to'])
(to/'amd').mkdir(parents=True)
(to/'amd/model.bin').write_text('model')
(to/'amd/LICENSE.txt').write_text('short text')
(to/'plan.json').write_text(version)
(to/'redstone.json').write_text(json.dumps({'v': 1, 'made_by': version, 'files': {'plan.json': '', 'amd/model.bin': ''}, 'tested': {}}))
said(0)
'''
NEURAL = r'''
import json, sys
from pathlib import Path
f = Path(sys.argv[2])/'neural'/sys.argv[3]/'redstone.json'
sys.exit(0 if f.is_file() and json.loads(f.read_text()).get('fits') else 4)
'''
NEURAL_TEST = r'''
/bin/mkdir -p "$1/neural/$3"
echo '{"fits": true, "v": 1, "made_by": "x", "files": {}, "tested": {}}' > "$1/neural/$3/redstone.json"
echo "$ANSWER"
case "$ANSWER" in *'"ok":true'*) exit 0;; esac
exit 1
'''
MAC = {'chip': 'Apple M9', 'macos': '99.1', 'build': '99A1'}


class Base(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.top = Path(os.path.realpath(d.name))
        self.fake, self.home = self.top/'fake', self.top/'home'
        self.fake.mkdir()
        self.home.mkdir()
        self.folder = self.home/'redstone'
        self.version('one')
        self.good, self.bad = self.fake/'good/spirv-cross', self.fake/'bad/spirv-cross'
        for tool, text in ((self.good, '# good tool'), (self.bad, '# other')):
            tool.parent.mkdir()
            tool.write_text(text)
            tool.chmod(0o755)
        for name, text in (('convert.py', CONVERT), ('neural.py', NEURAL), ('neural.sh', NEURAL_TEST), ('smoke.sh', 'echo "$SMOKE"\n')):
            (self.fake/name).write_text(text)
        self.dll, self.licence = self.fake/'a.dll', self.fake/'licence.md'
        self.dll.write_bytes(b'MZ not really')
        self.licence.write_bytes(b'the whole licence')

        def piece(real, path):
            data = path.read_bytes()
            return real._replace(size=len(data), sha256=hashlib.sha256(data).hexdigest())
        for name, value in dict(CONVERT=self.fake/'convert.py', NEURAL=self.fake/'neural.py', NEURAL_TEST=self.fake/'neural.sh', SMOKE=self.fake/'smoke.sh', DLL=piece(setup.DLL, self.dll),
                                LICENCE=piece(setup.LICENCE, self.licence), this_mac=lambda: dict(MAC), fetch=self.fetch, keep_tool=self.keep).items():
            p = mock.patch.object(setup, name, value)
            p.start()
            self.addCleanup(p.stop)
        self.environ(WINMAC_REDSTONE_ROOT=str(self.folder), PATH=str(self.good.parent), SMOKE='{"ok":true,"way":"m5","ms":3.5,"build_s":1,"why":""}', ANSWER='{"ok":true,"ms":5.0,"paced":9.0,"off":1.0,"why":""}')
        p = mock.patch.object(setup, 'tools', lambda folder, real=setup.tools: [t for t in real(folder) if self.top in t.parents])      # not what this Mac has
        p.start()
        self.addCleanup(p.stop)
        self.fetched = []

    def environ(self, **values):
        p = mock.patch.dict(os.environ, values)
        p.start()
        self.addCleanup(p.stop)

    def version(self, v):
        (self.fake/'version').write_text(v)

    def fetch(self, pieces, to):
        self.fetched += [p.name for p in pieces]
        to.mkdir(parents=True, exist_ok=True)
        for p in pieces:
            (to/p.name).write_bytes({setup.DLL.name: self.dll, setup.LICENCE.name: self.licence}[p.name].read_bytes())

    @staticmethod
    def keep(tool, fresh):
        (fresh/'tool').mkdir(exist_ok=True)
        (fresh/'tool/spirv-cross').write_bytes(Path(tool).read_bytes())
        (fresh/'tool/spirv-cross').chmod(0o755)

    def call(self, *words):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out), mock.patch.object(sys, 'stdin', io.StringIO('')):
            code = setup.main(list(words))
        self.assertEqual([p.name for p in self.home.iterdir() if p.name.startswith('.')], [], 'something temporary was left')
        return code, out.getvalue()


class Install(Base):
    def test_first_time(self):
        self.assertEqual(self.call('--check')[0], 1)
        code, said = self.call()                                    # nobody there who could answer
        self.assertEqual((code, self.fetched), (1, []), said)
        for word in ('GitHub', 'MIT', 'never run', 'deleted afterwards', str(self.folder)):
            self.assertIn(word, said)
        self.assertFalse(self.folder.exists())
        code, said = self.call('--yes')
        self.assertEqual((code, self.fetched), (0, [setup.LICENCE.name, setup.DLL.name]), said)
        self.assertEqual({p.name for p in self.folder.iterdir()}, {'amd', 'plan.json', 'redstone.json', 'tool'})      # and not AMD's file
        self.assertEqual((self.folder/'amd/LICENSE.txt').read_text(), 'the whole licence')
        self.assertEqual(json.loads((self.folder/'redstone.json').read_text())['tested'], dict(MAC, ok=True, way='m5', ms=3.5, build_s=1))
        self.assertEqual(self.call('--check')[0], 0)
        self.fetched.clear()
        self.assertEqual((self.call()[0], self.fetched), (0, []))   # once more: nothing to do, no question

    def test_question(self):
        for answer, code in (('n', 1), ('', 1), ('y', 0)):
            with mock.patch('builtins.input', lambda _, a=answer: a), mock.patch.object(sys, 'stdin', mock.Mock(isatty=lambda: True)), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(setup.main([]), code, answer)
            self.assertEqual(self.folder.exists(), not code)

    def test_local_files(self):
        code, said = self.call('--yes', '--dll', str(self.dll), '--licence', str(self.licence))
        self.assertEqual((code, self.fetched), (0, []), said)
        self.assertTrue(self.dll.is_file() and self.licence.is_file())
        self.assertEqual((self.folder/'amd/LICENSE.txt').read_text(), 'the whole licence')
        self.dll.write_bytes(b'MZ something els')
        before = (self.folder/'redstone.json').read_bytes()
        code, said = self.call('--yes', '--dll', str(self.dll))
        self.assertEqual(code, 1)
        self.assertIn('SHA-256', said)
        self.assertEqual(((self.folder/'redstone.json').read_bytes(), self.dll.is_file()), (before, True))

    def test_another_version(self):
        """Made anew out of its own amd/, without a question or a download; what was made for the Neural Engine and what is not ours comes along"""
        self.call('--yes')
        self.fetched.clear()
        (self.folder/'neural/2304x1440').mkdir(parents=True)
        (self.folder/'mine.txt').write_text('mine')
        self.version('two')
        self.environ(PATH='/nowhere')                               # the kept spirv-cross is enough
        self.assertEqual(self.call('--check')[0], 3)
        code, said = self.call()
        self.assertEqual((code, self.fetched, (self.folder/'plan.json').read_text()), (0, [], 'two'), said)
        self.assertEqual((self.folder/'amd/LICENSE.txt').read_text(), 'the whole licence')
        self.assertTrue((self.folder/'neural/2304x1440').is_dir() and (self.folder/'mine.txt').is_file())
        self.assertIn('--neural 2304x1440', said)

    def test_made_again(self):
        """WinMac.app's Reinstall: out of its own folder, though it is good, without a download and with everything that was there"""
        self.call('--yes')
        self.fetched.clear()
        (self.folder/'neural/2304x1440').mkdir(parents=True)
        before = (self.folder/'redstone.json').stat().st_ino
        code, said = self.call('--from', str(self.folder), '--yes')
        self.assertEqual((code, self.fetched), (0, []), said)
        self.assertNotEqual((self.folder/'redstone.json').stat().st_ino, before)
        self.assertEqual((self.folder/'amd/LICENSE.txt').read_text(), 'the whole licence')
        self.assertTrue((self.folder/'neural/2304x1440').is_dir() and (self.folder/'tool/spirv-cross').is_file())
        self.assertEqual(self.call('--check')[0], 0)

    def test_damaged(self):
        self.call('--yes')
        self.fetched.clear()
        (self.folder/'plan.json').unlink()
        self.assertEqual(self.call('--check')[0], 4)
        self.assertEqual((self.call()[0], self.fetched), (0, []))
        (self.folder/'plan.json').unlink()
        (self.folder/'amd/model.bin').write_text('mod')             # now only AMD's file helps, and for that it asks
        self.assertEqual((self.call()[0], self.fetched), (1, []))
        self.assertEqual((self.call('--yes')[0], self.fetched), (0, [setup.LICENCE.name, setup.DLL.name]))

    def test_the_test_says_no(self):
        """What does not work on this graphics chip never gets the name, and what was there stays"""
        with mock.patch.dict(os.environ, SMOKE='{"ok":false,"why":"far off"}'):
            code, said = self.call('--yes')
            self.assertEqual((code, 'far off' in said, self.folder.exists()), (1, True, False), said)
        self.call('--yes')
        self.version('two')
        with mock.patch.dict(os.environ, SMOKE='{"ok":false,"why":"far off"}'):
            self.assertEqual(self.call('--yes')[0], 1)
        self.assertEqual((self.folder/'plan.json').read_text(), 'one')

    def test_another_chip(self):
        """A folder that came from another Mac is only tested once more"""
        self.call('--yes')
        self.fetched.clear()
        setup.write_tested(self.folder, dict(MAC, chip='Apple M8', ok=True))
        self.assertEqual(self.call('--check')[0], 4)
        self.assertEqual((self.call()[0], self.fetched, self.call('--check')[0]), (0, [], 0))

    def test_foreign_folder(self):
        self.folder.mkdir()
        self.assertEqual(self.call('--yes')[0], 0)                  # an empty one may be there
        self.assertEqual(self.call('--remove', '--yes')[0], 0)
        self.folder.mkdir()
        (self.folder/'photo').write_text('mine')
        for words in (('--yes',), ('--remove', '--yes')):
            self.assertEqual(self.call(*words)[0], 1)
        self.assertEqual([p.name for p in self.folder.iterdir()], ['photo'])
        for name in ('redstone', '/', str(Path.home())):
            with mock.patch.dict(os.environ, WINMAC_REDSTONE_ROOT=name):
                self.assertEqual(self.call('--yes')[0], 1, name)

    def test_remove(self):
        self.call('--yes')
        (self.folder/'mine.txt').write_text('mine')
        (self.folder/'neural/1920x1080').mkdir(parents=True)
        self.assertEqual(self.call('--remove')[0], 1)               # nobody there who could answer
        self.assertTrue((self.folder/'plan.json').is_file())
        self.assertEqual(self.call('--remove', '--yes')[0], 0)
        self.assertEqual([p.name for p in self.folder.iterdir()], ['mine.txt'])
        (self.folder/'mine.txt').unlink()
        self.folder.rmdir()
        self.assertEqual(self.call('--remove', '--yes')[0], 0)

    def test_tool(self):
        """Without a spirv-cross that fits the right one is built, but only from the listed files"""
        self.environ(PATH=str(self.bad.parent))
        source = self.fake/'source'
        source.mkdir()
        for name in setup.KHRONOS_FILES:
            (source/name).write_text('int main() {}')
        code, said = self.call('--yes', '--dll', str(self.dll), '--spirv-src', str(source))
        self.assertEqual((code, self.folder.exists()), (1, False))
        self.assertIn("is not Khronos' file of that name", said)
        with mock.patch.object(setup, 'build_tool', lambda _, work: self.good):
            self.assertEqual(self.call('--yes', '--dll', str(self.dll), '--spirv-src', str(source))[0], 0)
        self.assertEqual((self.folder/'tool/spirv-cross').read_text(), '# good tool')

    def test_one_at_a_time(self):
        with setup.workshop(self.folder):
            with self.assertRaises(setup.Stop):
                with setup.workshop(self.folder):
                    pass
        left = self.home/(setup.STAGE+'left')                       # from a time the power went out
        left.mkdir()
        with setup.workshop(self.folder):
            self.assertFalse(left.exists())


class Neural(Base):
    def test_neural(self):
        self.assertEqual(self.call('--neural', '2304x1440')[0], 1)  # Redstone itself first
        self.call('--yes')
        self.assertEqual(self.call('--neural-ready', '2304x1440')[0], 1)
        code, said = self.call('--neural', '2304x1440')
        self.assertEqual(code, 0, said)
        tested = json.loads((self.folder/'neural/2304x1440/redstone.json').read_text())['tested']
        self.assertEqual(tested, dict(MAC, ok=True, ms=5.0, paced=9.0, off=1.0))
        self.assertIn('up to 30 real frames', said)
        self.assertEqual(self.call('--neural-ready', '2304x1440')[0], 0)
        with mock.patch.dict(MAC, build='99A2'):                    # after an update of macOS
            self.assertEqual(self.call('--neural-ready', '2304x1440')[0], 1)
        with mock.patch.dict(os.environ, ANSWER='{"ok":false,"ms":5.0,"paced":50.0,"why":"too late"}'):
            self.assertEqual(self.call('--neural', '2304x1440')[0], 2)
        self.assertEqual(json.loads((self.folder/'neural/2304x1440/redstone.json').read_text())['tested'], dict(MAC, ok=False, ms=5.0, paced=50.0, why='too late'))
        self.assertEqual(self.call('--neural-ready', '2304x1440')[0], 2)

    def test_sizes(self):
        self.call('--yes')
        self.assertEqual(self.call('--neural', '1920x1088')[0], 1)
        for words in (('--neural', '../x'), ('--neural-ready', 'x'), ('--check', '--remove')):
            with self.assertRaises(SystemExit) as e:
                self.call(*words)
            self.assertEqual(e.exception.code, 2)


class Pieces(unittest.TestCase):
    def test_same_file(self):
        """setup.py loads the file that amd.py reads"""
        self.assertEqual((setup.DLL.size, setup.DLL.sha256), amd.DLL)
        self.assertTrue(all(p.url.startswith('https://') for p in (setup.DLL, setup.LICENCE, *setup.khronos())))
        self.assertEqual(len({p.sha256 for p in setup.khronos()}), 28)

    def test_stopped(self):
        """A program that is stopped takes everything it started with it"""
        with tempfile.TemporaryDirectory() as d:
            program = 'import sys; sys.path.insert(0, %r); import setup, signal\ndef no(*_): raise KeyboardInterrupt\nsignal.signal(signal.SIGTERM, no)\nsetup.run(["/bin/sh", "-c", "sleep 60 & echo $! > %s/pid; wait"], 60)' % (str(HERE), d)
            p = subprocess.Popen([sys.executable, '-I', '-B', '-c', program], stderr=subprocess.DEVNULL)
            for _ in range(200):
                if (Path(d)/'pid').is_file() and (Path(d)/'pid').read_text().strip():
                    break
                time.sleep(0.05)
            child = int((Path(d)/'pid').read_text())
            p.send_signal(signal.SIGTERM)
            p.wait(20)
            time.sleep(0.2)
            with self.assertRaises(ProcessLookupError):
                os.kill(child, 0)

    def test_wrong_download(self):
        """What is not the expected file is not used. curl gets an address that nobody answers, so nothing leaves this Mac."""
        with tempfile.TemporaryDirectory() as d, contextlib.redirect_stderr(io.StringIO()):
            piece = setup.Piece('a', '0'*64, 5, 'http://127.0.0.1:9/a')      # and http is refused before that
            with self.assertRaises(setup.Stop):
                setup.fetch([piece], Path(d)/'x')
            (Path(d)/'a').write_bytes(b'12345')
            self.assertFalse(setup.fits(Path(d)/'a', piece))


if __name__ == '__main__':
    unittest.main()
