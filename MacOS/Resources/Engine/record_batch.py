"""Match list rows to file provenance, verify a completed recording and commit one CSV row."""
import csv
import hashlib
import io
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import uuid
import unicodedata
from pathlib import Path
from urllib.parse import unquote, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
from finalize_recording import finalize
from verify_media import verify
from video_date_quality import atomic_json, identity, organize, primary_video

VERIFIED = {'已下載並驗證', '既有成品（已驗證）'}
FIELDS = set('清單行 片號 來源版本 狀態 檔案位置 解析度 片長秒數 備註 本次查核'.split())


def load(csvfile, listing):
    raw = csvfile.read_bytes()
    rows = list(csv.DictReader(io.StringIO(raw.decode('utf-8-sig'), newline='')))
    urls = [line.strip() for line in listing.read_text(encoding='utf-8-sig').splitlines() if line.strip()]
    if not rows or not FIELDS <= rows[0].keys() or len(rows) != len(urls):
        raise ValueError('CSV 欄位或清單筆數不符')
    for i, (row, url) in enumerate(zip(rows, urls), 1):
        parsed = urlsplit(url)
        if (row['清單行'] != str(i) or parsed.scheme not in ('https','http') or not parsed.hostname or
                unquote(parsed.path).rstrip('/').split('/')[-1].casefold() != row['來源版本'].casefold()):
            raise ValueError(f'第 {i} 行網址與來源版本不符')
    return raw, rows, urls


def metadata(path):
    ffmpeg = Path(os.environ.get('YTDL_FFMPEG', 'ffmpeg'))
    cmd = [str(ffmpeg.with_name('ffprobe')), '-v','error','-show_streams','-show_format','-of','json',str(path)]
    info = json.loads(subprocess.check_output(cmd, timeout=45))
    video = primary_video(info['streams'])
    if not video: raise ValueError('檔案缺少影片軌')
    if not any(s['codec_type']=='audio' for s in info['streams']):
        raise ValueError('檔案缺少音軌')
    return float(info['format']['duration']), f"{video['width']}×{video['height']}", info['format'].get('tags',{})


def wherefrom(path):
    result = subprocess.run(['/usr/bin/xattr','-px','com.apple.metadata:kMDItemWhereFroms',str(path)],capture_output=True)
    if result.returncode: return []
    try: return plistlib.loads(bytes.fromhex(result.stdout.decode()))
    except (ValueError, plistlib.InvalidFileException): return []


def inventory(destination):
    files = {}
    for parent, dirs, names in os.walk(destination):
        dirs[:] = [d for d in dirs if not d.startswith('.') and not d.endswith('.parts')
                   and Path(parent)/d != destination/'work'/'video-date-quality']
        for name in names:
            if not name.startswith('.') and Path(name).suffix.lower() in ('.mp4','.mkv','.mov','.webm','.ts','.m4v'):
                files.setdefault(unicodedata.normalize('NFC',name).casefold(),[]).append(Path(parent)/name)
    return files


def plan(csvfile, listing, destination):
    _, rows, urls = load(csvfile, listing)
    files = None
    jobs = []
    for row,url in zip(rows,urls):
        expected = float(row['片長秒數'] or 0) if re.fullmatch(r'[\d.]+',row['片長秒數'] or '') else 0
        paths = [Path(s) for s in row['檔案位置'].split(' | ') if s]
        known = [p for p in paths if p.is_file()]
        state = 'done' if row['狀態'] in VERIFIED and known else 'queued'
        candidates = set(known)
        code = re.compile(r'(?<![a-z0-9])'+re.escape(row['片號'].casefold())+r'(?![a-z0-9])')
        if state != 'done':
            if files is None: files = inventory(destination)
            for name, alternatives in files.items():
                if code.search(name): candidates.update(alternatives)
        path = str(known[0]) if state == 'done' else ''
        evidence, audits = '', []
        if state != 'done':
            for candidate in sorted(candidates):
                try:
                    length,res,tags=metadata(candidate)
                    sources=wherefrom(candidate)+[str(v) for v in tags.values()]
                    proof=url in sources
                    audits.append({'path':str(candidate),'seconds':length,'resolution':res,'pageMatched':proof})
                    if proof and not path:
                        path,evidence=str(candidate),'檔案來源包含清單中的完整播放頁網址'
                except (OSError,ValueError,StopIteration,subprocess.SubprocessError) as exc:
                    audits.append({'path':str(candidate),'error':str(exc)})
            if path and expected>0: state='check'
        jobs.append(dict(id=int(row['清單行']),code=row['片號'],version=row['來源版本'],url=url,state=state,
                         path=path,duration=expected,note=evidence,audit=audits))
    return jobs


def play_tail(path):
    helper = Path(__file__).resolve().parents[1] / 'PlayTail'
    return subprocess.check_output([str(helper), str(path)], text=True, timeout=45).strip()


def compatible_copy(source, destination, expected, original_name=None):
    """Retain the original and publish a second file only after actual AVPlayer playback."""
    ffmpeg = os.environ.get('YTDL_FFMPEG', 'ffmpeg')
    stamp = source.stat()
    key = hashlib.sha256(os.fsencode(source.resolve()) + f'/{stamp.st_size}/{stamp.st_mtime_ns}'.encode()).hexdigest()
    tag = 'mediaqueue-compat-' + key
    prefix = Path(original_name or source.name).stem.encode('utf-8')[:200].decode('utf-8', 'ignore')
    target = destination / (prefix + '（相容版）.mp4')
    recovery = destination / 'work' / 'video-date-quality' / (tag + '.json')
    if recovery.is_file() and not target.exists():
        saved = json.loads(recovery.read_text())
        result = organize(target, destination, original=saved)
        if result['status'] != 'organized':
            raise ValueError(result['warning'] + '。保留位置：' + result['path'])
        target = Path(result['path'])
    if target.exists():
        length, resolution, tags = metadata(target)
        if tags.get('comment') != tag or abs(length - expected) > 2 or resolution != metadata(source)[1]:
            raise FileExistsError('目的地已有其他同名相容版，保留原檔待核對')
        verify(target, expected, True, True)
        playback = play_tail(target)
        return archive_compatible(target, destination, recovery), playback

    def convert(target, start=None):
        seek = ['-ss', str(start)] if start is not None else []
        subprocess.run([ffmpeg, '-nostdin', '-v', 'error', '-xerror', '-n', *seek, '-i', str(source),
                        '-map', '0:V:0', '-map', '0:a:0', '-c:v', 'h264_videotoolbox',
                        '-allow_sw', '0', '-q:v', '65', '-pix_fmt', 'yuv420p', '-c:a', 'aac',
                        '-b:a', '192k', '-metadata', 'comment=' + tag, '-movflags', '+faststart', str(target)],
                       check=True, timeout=max(120, int(expected * 2)) if start is None else 90)
    with tempfile.TemporaryDirectory(prefix='.compat-', dir=destination) as tmp:
        if expected > 20:
            sample = Path(tmp) / 'tail.mp4'
            convert(sample, expected - 12)
            play_tail(sample)
        movie = Path(tmp) / 'full.mp4'
        convert(movie)
        verify(movie, expected, True, True)
        duration, resolution, _ = metadata(movie)
        original_duration, original_resolution, _ = metadata(source)
        if abs(duration - original_duration) > 2 or resolution != original_resolution:
            raise ValueError('相容版與原錄製的片長或解析度不符')
        playback = play_tail(movie)
        subprocess.run(['/bin/mv', '-n', str(movie), str(target)], check=True)
        if movie.exists(): raise FileExistsError('相容版名稱衝突，保留原檔')
        return archive_compatible(target, destination, recovery), playback


def archive_compatible(target, root, recovery):
    if target.parent != root:
        return target
    if recovery.parent.resolve() != root.resolve() / 'work' / 'video-date-quality':
        raise ValueError('對照紀錄位置是符號連結')
    recovery.parent.mkdir(parents=True, exist_ok=True)
    atomic_json(recovery, identity(target))
    result = organize(target, root)
    if result['status'] != 'organized':
        raise ValueError(result['warning'] + '。保留位置：' + result['path'])
    return Path(result['path'])


def publish(csvfile, listing, job, path, destination, verified_file=None, original_name=None):
    expected=job['duration']
    if expected<=0: raise ValueError('缺少來源片長')
    stamp=path.stat()
    length,res,_=metadata(path)
    if abs(length-expected)>2: raise ValueError('成品片長與來源差異超過兩秒')
    # The fresh stage already passed these decode checks. A recovered file always rechecks.
    if verified_file != (stamp.st_dev, stamp.st_ino, stamp.st_size, stamp.st_mtime_ns):
        verify(path,expected,True,True)
    original = path
    compatible = False
    try:
        playback = play_tail(original)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        path, playback = compatible_copy(original, destination, expected, original_name)
        compatible = True
        playback = 'H.264 相容版；' + playback
    if (original.stat().st_size, original.stat().st_mtime_ns) != (stamp.st_size, stamp.st_mtime_ns):
        raise ValueError('驗證中檔案有變動')
    raw,rows,urls=load(csvfile,listing)
    row=rows[job['id']-1]
    if urls[job['id']-1]!=job['url'] or row['來源版本']!=job['version'] or row['片號']!=job['code']:
        raise ValueError('清單已變動')
    if row['狀態'] in VERIFIED and Path(row['檔案位置']).is_file(): return Path(row['檔案位置']), playback
    warning = ''
    if job.get('stage') and not compatible and path.parent == destination:
        width, height = (int(value) for value in res.split('×'))
        result = organize(path, destination, measured=(width, height, length))
        if result['status'] != 'organized':
            raise ValueError(result['warning'] + '。保留位置：' + result['path'])
        path, warning = Path(result['path']), result['warning']
    row.update({'狀態':'已下載並驗證','檔案位置':str(path),'解析度':res,'片長秒數':f'{length:.3f}',
                '備註':job['note']+('；H.264 相容版，原錄製已保留' if compatible else '')+'；AVPlayer 靜音實播片尾通過。'+warning,'本次查核':'本機 App 批次錄製與片尾實播'})
    with tempfile.NamedTemporaryFile('w',encoding='utf-8-sig',newline='',dir=csvfile.parent,delete=False) as f:
        tmp=Path(f.name)
        try:
            writer=csv.DictWriter(f,fieldnames=list(row),lineterminator='\r\n' if b'\r\n' in raw else '\n')
            writer.writeheader(); writer.writerows(rows); f.flush(); os.fsync(f.fileno())
            if csvfile.read_bytes()!=raw: raise ValueError('CSV 同時被修改，保留成品待重試')
            shutil.copymode(csvfile,tmp); os.replace(tmp,csvfile)
        finally: tmp.unlink(missing_ok=True)
    return path, playback


def finish(csvfile,listing,job,destination):
    verified_file, original_name = None, None
    # A unique, deterministic name makes a successful move recoverable after an interruption.
    if job.get('stage'):
        stage=Path(job['stage'])
        if stage.parent!=destination or not re.fullmatch(r'\.recording-[0-9A-Fa-f-]{36}',stage.name):
            raise ValueError('錄製暫存位置不符')
        name=re.sub(r'[^\w.-]', '_',job['version'])[:100]
        path=destination/(name+'（錄製）-'+stage.name[11:]+'.mp4')
        original_name = path.name
        archive_stamp = stage/'archive-source.json'
        movie=stage/'verified.mp4'
        receipt=stage/'publish.json'
        marker=('batch-reservation:'+stage.name).encode()
        def fingerprint(file):
            size=file.stat().st_size
            digest=hashlib.sha256()
            with file.open('rb') as src:
                for start in (0,size//2,max(0,size-65536)):
                    src.seek(start); digest.update(src.read(65536))
            return [size,digest.hexdigest()]
        def is_reserved():
            return path.stat().st_size==len(marker) and path.read_bytes()==marker
        if not receipt.is_file():
            if path.exists(): raise FileExistsError('目的地有其他檔案，保留暫存')
            for derived in [movie,*stage.glob('ordered-track-*.mp4')]:
                if derived.exists(): derived.rename(stage/(derived.name+'.prior-'+uuid.uuid4().hex))
            finalize(stage,job['duration'],job['duration'])
            stamp = movie.stat()
            verified_file = (stamp.st_dev, stamp.st_ino, stamp.st_size, stamp.st_mtime_ns)
            tmp=stage/'publish.tmp'
            tmp.write_text(json.dumps(fingerprint(movie)));os.replace(tmp,receipt)
        saved=json.loads(receipt.read_text())
        if movie.is_file():
            if fingerprint(movie)!=saved: raise ValueError('合併檔案已變動')
            if not path.exists():
                with path.open('xb') as reservation:
                    reservation.write(marker);reservation.flush();os.fsync(reservation.fileno())
            if not is_reserved(): raise FileExistsError('目的檔案已有內容，保留暫存')
            os.replace(movie,path)
        if path.is_file():
            if not archive_stamp.is_file():
                atomic_json(archive_stamp, identity(path))
        elif archive_stamp.is_file():
            result = organize(path, destination, original=json.loads(archive_stamp.read_text()))
            if result['status'] != 'organized': raise ValueError(result['warning'] + '。保留位置：' + result['path'])
            path = Path(result['path'])
        if not path.is_file() or fingerprint(path)!=saved: raise ValueError('交付檔案與合併紀錄不符')
    else: path=Path(job['path'])
    path,playback=publish(csvfile,listing,job,path,destination,verified_file,original_name)
    if job.get('stage') and stage.is_dir():
        def cleanup_error(_func,_path,exc):
            if not isinstance(exc[1],FileNotFoundError): raise exc[1]
        try: shutil.rmtree(stage,onerror=cleanup_error)
        except OSError as exc: playback+=f"；已保留部分暫存：{exc.strerror}"
    return {'path':str(path),'playback':playback}


if __name__=='__main__':
    try:
        action,cs,ls,dest,*args=sys.argv[1:]
        cs,ls,dest=map(Path,(cs,ls,dest))
        if not dest.is_dir(): raise ValueError('目的磁碟未掛載')
        result=plan(cs,ls,dest) if action=='plan' else finish(cs,ls,json.loads(args[0]),dest)
        print(json.dumps(result,ensure_ascii=False))
    except Exception as error:
        print(str(error),file=sys.stderr);sys.exit(1)
