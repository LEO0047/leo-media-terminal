import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Resources/Engine"))
from video_date_quality import identity, mapping, organize, primary_video, quality


class QualityTests(unittest.TestCase):
    def test_short_edge_and_bitrate_thresholds(self):
        for edge, size, expected in [(699, 500_000, "480p"), (700, 124_999, "720L"),
                                     (720, 125_000, "720M"), (999, 187_499, "720M"),
                                     (720, 187_500, "720H"), (1000, 1, "1080p"),
                                     (1300, 1, "1440p"), (2000, 1, "2160p")]:
            for width, height in [(edge, 3840), (3840, edge)]:
                with self.subTest(width=width, size=size):
                    self.assertEqual(quality(width, height, 1, size), expected)

    def test_main_track(self):
        tracks = [dict(index=0, disposition=dict(attached_pic=1, default=1)),
                  dict(index=1), dict(index=2, disposition=dict(default=1))]
        self.assertEqual(primary_video(tracks)["index"], 2)


@unittest.skipUnless(sys.platform == "darwin", "uses macOS file creation time and rename semantics")
class PublicationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.source = self.root / "原名 [同名2].mp4"
        self.source.write_bytes(b"fixture bytes")
        self.stamp = identity(self.source)
        self.measured = (1920, 1080, 1)

    def publish(self, **kwargs):
        return organize(self.source, self.root, measured=self.measured, **kwargs)

    def test_publish_replay_and_idempotence(self):
        side = self.source.with_name("._" + self.source.name)
        side.write_bytes(b"test sidecar")
        result = self.publish()
        self.assertEqual(result["status"], "organized", result)
        final = Path(result["path"])
        self.assertEqual(final.name, "[1080p] " + self.source.name)
        self.assertEqual(identity(final), self.stamp)
        self.assertEqual(final.read_bytes(), b"fixture bytes")
        self.assertEqual(final.with_name("._" + final.name).read_bytes(), b"test sidecar")
        self.assertFalse(side.exists())
        self.assertEqual(self.publish(original=self.stamp), result)
        self.assertEqual(organize(final, self.root, measured=self.measured), result)
        record = mapping(self.root, self.source, self.source.name, self.stamp)
        self.assertEqual(json.loads(record.read_text())["state"], "done")

    def test_interrupted_reservation(self):
        def interrupt_after_reserving(source, target, marker):
            with target.open("xb") as reserved:
                reserved.write(marker)
            raise KeyboardInterrupt

        with patch("video_date_quality._move", side_effect=interrupt_after_reserving):
            with self.assertRaises(KeyboardInterrupt):
                self.publish()
        result = self.publish()
        self.assertEqual(result["status"], "organized", result)
        self.assertEqual(Path(result["path"]).read_bytes(), b"fixture bytes")

    def test_existing_prefix_and_conflict(self):
        result = self.publish(name="[720M] 我的影片.mp4")
        final = Path(result["path"])
        self.assertEqual(final.name, "[720M] 我的影片.mp4")
        self.assertIn("1080p", result["warning"])
        self.source.write_bytes(b"second file")
        collision = self.publish(name=final.name)
        self.assertEqual(collision["status"], "pending")
        self.assertEqual(self.source.read_bytes(), b"second file")
        self.assertEqual(final.read_bytes(), b"fixture bytes")

    def test_unsafe_inputs_stay_in_place(self):
        symlink = self.root / "link.mp4"
        try:
            symlink.symlink_to(self.source)
        except OSError:  # exFAT does not implement symbolic links
            pass
        else:
            self.assertEqual(organize(symlink, self.root, measured=self.measured)["status"], "pending")
        for name in ["._hidden.mp4", "../escape.mp4", "note.txt", "片" * 256 + ".mp4"]:
            with self.subTest(name=name):
                self.assertEqual(self.publish(name=name)["status"], "pending")
                self.assertTrue(self.source.exists())
        for measured in [(0, 1080, 1), (1920, 1080, float("nan")), (1920, 1080, 0)]:
            self.assertEqual(organize(self.source, self.root, measured=measured)["status"], "pending")
        with patch("video_date_quality.identity", side_effect=ValueError("無可靠建立時間")):
            self.assertEqual(self.publish()["status"], "pending")
        self.assertTrue(self.source.exists())


if __name__ == "__main__":
    unittest.main()
