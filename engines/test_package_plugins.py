"""Regression tests for per-CPU SHIOLINK hosts. No compiler or .NET SDK required."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

package = runpy.run_path(str(Path(__file__).with_name('package-plugins.py')))['package']


class HostPackagingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.source = self.root / 'probe'
        self.source.mkdir()
        self.output = self.root / 'out'
        self.manifest = self.output / 'packages/probe.plugin/Contents/Resources/engine.json'
        for name in ('apple', 'intel', 'other', '../outside'):
            path = self.source / name
            path.write_text('fixture')
            path.chmod(0o700)
        (self.source / 'data').write_text('not executable')
        self.entry = dict(id='probe', kind='shiolink', executable='probe/apple',
                          architectureExecutables={'arm64': 'probe/apple', 'x86_64': 'probe/intel'},
                          architectures=['arm64', 'x86_64'])

    def test_relative_host_paths_and_legacy_descriptor(self):
        package(self.root, self.entry, self.output, False)
        host = json.loads(self.manifest.read_text())
        self.assertEqual(host['architectureExecutables'], {'arm64': 'apple', 'x86_64': 'intel'})
        self.assertEqual(host['executable'], 'apple')
        del self.entry['architectureExecutables']
        package(self.root, self.entry, self.output, False)
        self.assertNotIn('architectureExecutables', json.loads(self.manifest.read_text()))

    def test_reject_bad_descriptor_before_replacing_existing_package(self):
        package(self.root, self.entry, self.output, False)
        original = self.manifest.read_bytes()
        (self.source / 'escape').symlink_to(self.root / 'outside')
        invalid = [dict(executable='other'), dict(kind='native'), dict(architectures=['arm64']),
                   dict(architectures=['arm64', 'x86_64', 'arm64']), dict(architectureExecutables={})]
        for path in ('../outside', 'data', 'escape', 'missing', '/absolute', './intel', 'probe//intel', None):
            invalid.append(dict(architectureExecutables={'arm64': 'apple', 'x86_64': path}))
        for changes in invalid:
            with self.subTest(changes=changes):
                with self.assertRaises(ValueError):
                    package(self.root, {**self.entry, **changes}, self.output, False)
                self.assertEqual(self.manifest.read_bytes(), original)


if __name__ == '__main__':
    unittest.main()
