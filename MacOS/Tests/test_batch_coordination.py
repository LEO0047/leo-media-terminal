"""Exercise two independent CLI agents against an isolated, synthetic worker."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

CLI = Path(__file__).resolve().parents[2] / 'Agent/media-terminal/scripts/leo-video-batch'


class BatchCoordinationTests(unittest.TestCase):
    def test_only_starter_waits_for_shared_run(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            # Path.home() in each subprocess points to the fixture, including on macOS.
            env = dict(os.environ, HOME=str(root))
            worker = root / 'Applications/本機影片下載器.app/Contents/MacOS/GetTheFile'
            worker.parent.mkdir(parents=True)
            worker.write_text("#!/bin/sh\ncd \"$HOME\" || exit 3\nprintf 'start\\n' >> starts\n"
                              "while [ ! -f finished ]; do sleep 0.1; done\n"
                              "echo '{\"event\":\"done\",\"message\":\"fixture complete\"}'\n")
            worker.chmod(0o755)
            csv, urls = root/'batch.csv', root/'urls.txt'
            csv.touch()
            urls.touch()
            cmd = [sys.executable, str(CLI), 'run', str(csv), str(urls), str(root)]
            with subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, text=True) as owner:
                try:
                    until = time.monotonic() + 10
                    while not (root/'starts').exists() and time.monotonic() < until:
                        time.sleep(0.05)
                    self.assertTrue((root/'starts').exists())
                    guest = json.loads(subprocess.check_output(cmd, env=env, text=True, timeout=5))
                    self.assertEqual(guest['status'], 'already_running')
                    self.assertIsNone(owner.poll())
                    status = json.loads(subprocess.check_output([*cmd[:2], 'status', str(csv)], env=env, text=True))
                    self.assertEqual((status['status'], status['run']), ('running', guest['run']))
                finally:
                    (root/'finished').touch()
                out, _ = owner.communicate(timeout=10)
                self.assertEqual(owner.returncode, 0)
                result = json.loads(out)
                self.assertEqual((result['status'], result['run']), ('done', guest['run']))
                self.assertEqual((root/'starts').read_text(), 'start\n')
