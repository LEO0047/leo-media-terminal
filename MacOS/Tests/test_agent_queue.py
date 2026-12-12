"""No web access, LaunchAgent or user data required."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / 'Agent/media-terminal/scripts/leo-video-queue'
URL = 'https://media.example/video.mp4?key=private'


class QueueTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.inbox = self.folder / 'inbox'
        self.inbox.mkdir()
        self.queue = runpy.run_path(str(SCRIPT))['main'].__globals__
        self.queue.update(ROOT=self.folder / 'queue', INBOX=self.inbox, DEST=self.folder)
        self.db = self.queue['connect']()
        self.addCleanup(self.db.close)

    def submit(self, kind='download', url=URL):
        with closing(self.queue['connect']()) as db:
            return self.queue['submit'](db, kind, [url], self.folder)['ids'][0]

    def test_concurrent_agents_share_work_and_status_is_private(self):
        with ThreadPoolExecutor(2) as pool:
            ids = list(pool.map(lambda _: self.submit(), range(2)))
        self.assertEqual(ids[0], ids[1])
        report = self.queue['status'](self.db, None)
        self.assertEqual(report['counts'], {'queued': 1})
        self.assertNotIn('private', json.dumps(report))

    def test_import_all_or_nothing_and_preserve_lists(self):
        (self.inbox / 'valid.txt').write_text(f'\ufeff# comment\n{URL}\n{URL}\n')
        (self.inbox / 'invalid.txt').write_text('https://media.example/another\nbad\n')
        with patch('time.sleep'):
            self.queue['import_inbox'](self.db)
        report = self.queue['status'](self.db, None)
        self.assertEqual(report['counts'], {'queued': 1})
        self.assertEqual(report['invalid_lists'], 1)
        self.assertEqual(len(list((self.folder / '已收件').glob('*.txt'))), 1)

    def test_memory_pressure_holds_then_worker_drains_once(self):
        self.submit()
        pressure = subprocess.CompletedProcess([], 0, stdout='2\n')
        with patch('sys.platform', 'darwin'), patch('subprocess.run', return_value=pressure):
            self.queue['drain'](self.db)
        report = self.queue['status'](self.db, None)
        self.assertEqual(report['items'][0]['reason'], 'memory_pressure')
        with patch.dict(self.queue, hold_reason=lambda job: None), patch('subprocess.run') as launch:
            launch.return_value = subprocess.CompletedProcess([], 0, stdout=b'{"status":"downloaded","path":"/file"}')
            self.queue['drain'](self.db)
            self.queue['drain'](self.db)
            self.assertEqual(launch.call_count, 1)
        self.assertEqual(self.queue['status'](self.db, None)['counts'], {'done': 1})

    def test_interrupted_recordings_need_review_and_downloads_can_resume(self):
        self.submit()
        self.submit('record')
        with self.db:
            self.db.execute("UPDATE jobs SET state='running'")
        self.queue['recover'](self.db)
        self.assertEqual(self.queue['status'](self.db, None)['counts'], {'queued': 1, 'issue': 1})

    def test_batch_uses_requested_limit_and_detects_changed_input(self):
        listing = self.folder / 'urls.txt'
        listing.write_text(URL)
        self.queue['submit'](self.db, 'batch', [self.folder / 'review.csv'], self.folder, listing, 2)
        job = self.db.execute('SELECT * FROM jobs').fetchone()
        with patch('subprocess.run') as launch:
            launch.return_value = subprocess.CompletedProcess([], 0, stdout=b'{"status":"done"}')
            self.assertEqual(self.queue['execute'](job)[0], 'done')
            self.assertEqual(launch.call_args.kwargs['env']['MEDIA_TERMINAL_RECORDING_LIMIT'], '2')
            listing.write_text('https://media.example/changed')
            self.assertEqual(self.queue['execute'](job)[1], 'listing_changed')
            self.assertEqual(launch.call_count, 1)
