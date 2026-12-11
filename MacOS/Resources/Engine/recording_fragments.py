"""Order clear fMP4 fragments by decode time if a player seeks or re-buffers."""
import struct
import subprocess


def boxes(file, end):
    while file.tell() < end:
        start = file.tell()
        head = file.read(8)
        if len(head) != 8:
            raise ValueError("不完整的 MP4 標頭")
        size, name = struct.unpack(">I4s", head)
        if size == 1:
            size = struct.unpack(">Q", file.read(8))[0]
        if not size:
            size = end - start
        payload = file.tell()
        limit = start + size
        if limit < payload or limit > end:
            raise ValueError("不完整的 MP4 片段")
        yield name, start, payload, limit
        file.seek(limit)


def decode_time(file, start, end):
    file.seek(start)
    for kind, _, payload, limit in boxes(file, end):
        if kind != b"traf":
            continue
        file.seek(payload)
        for name, _, body, _ in boxes(file, limit):
            if name == b"tfdt":
                file.seek(body)
                version = file.read(4)[0]
                return int.from_bytes(file.read(8 if version == 1 else 4), "big")
    raise ValueError("錄製片段缺少解碼時間")


def ordered_track(path):
    blocks = []
    current = None
    init_end = None
    with path.open("rb") as src:
        for name, start, payload, end in boxes(src, path.stat().st_size):
            if name == b"moov" and init_end is None:
                init_end = end
            elif name == b"moof":
                if current:
                    raise ValueError("錄製片段缺少影音資料")
                current = (decode_time(src, payload, end), start)
            elif name == b"mdat" and current:
                blocks.append((*current, end))
                current = None
    if current or not blocks or init_end is None:
        raise ValueError("無法讀取完整的錄製片段")
    if all(a[0] < b[0] for a,b in zip(blocks,blocks[1:])):
        return path
    ordered = path.with_name("ordered-" + path.name)
    with path.open("rb") as src, ordered.open("xb") as dst:
        dst.write(src.read(init_end))
        previous = None
        for timestamp, begin, end in sorted(blocks):
            if timestamp == previous:
                continue
            src.seek(begin)
            count = end - begin
            while count:
                chunk = src.read(min(count, 1024 * 1024))
                if not chunk:
                    raise ValueError("提前到達錄製檔結尾")
                dst.write(chunk)
                count -= len(chunk)
            previous = timestamp
    return ordered


def check_timeline(ffprobe, path, expected):
    # Container headers can advertise the full movie even when only a few fragments exist.
    args = [ffprobe, "-v", "error", "-show_packets", "-show_entries", "packet=stream_index,dts_time,duration_time",
            "-of", "csv=p=0", str(path)]
    timing = {}
    with subprocess.Popen(args, stdout=subprocess.PIPE, text=True) as proc:
        try:
            for line in proc.stdout:
                row = line.strip().split(",")
                if len(row)<3 or not row[0].isdigit():
                    continue
                track, time, step = int(row[0]), float(row[1]), float(row[2])
                first, last = timing.get(track, (time, time))
                if abs(time-last)>0.35:
                    raise ValueError(f"影音軌 {track} 在 {time:.2f} 秒出現時間缺口")
                timing[track] = first, time+step
        finally:
            proc.stdout.close()
        if proc.wait():
            raise ValueError("無法檢查影音封包")
    if len(timing)!=2 or any(abs(last-first-expected)>2 for first,last in timing.values()):
        raise ValueError("影音封包未涵蓋整支影片")
