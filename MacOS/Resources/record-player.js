// Runs in the app's isolated WebKit content world, after the Record button is pressed.
if (globalThis.leoRecording) throw new Error("播放器正在錄製。");
const bridge = webkit.messageHandlers.recordPlayer;
const videos = Array.from(document.querySelectorAll("video")).filter(v => {
    const r = v.getBoundingClientRect();
    return r.width > 0 && r.height > 0 && Number.isFinite(v.duration) && v.duration > 0;
});
const area = v => v.getBoundingClientRect().width * v.getBoundingClientRect().height;
const video = videos.sort((a, b) => area(b) - area(a))[0];
if (!video) throw new Error("請先在頁面播放主影片，等播放器顯示片長後再錄製。");
if (video.mediaKeys || video.webkitKeys) throw new Error("此播放器使用受保護的媒體。");
if (!window.MediaRecorder || !MediaRecorder.isTypeSupported("video/mp4"))
    throw new Error("這個 WebKit 版本未提供 MP4 影音錄製。");


const duration = video.duration;
const originalMuted = video.muted, originalVolume = video.volume, originalRate = video.playbackRate;
function enableSound() {
    if (video.muted) video.muted = false;
    if (video.volume === 0) video.volume = originalVolume || 1;
}
const events = new AbortController();
const listen = (event, handler) => video.addEventListener(event, handler, {signal: events.signal});
const clock = () => Math.min(duration, video.currentTime);
let recorder, stream, frames, audio, output, originalLoop = video.loop;
let mutedMonitor = monitorMuted;
let watchdog, lastPosition = 0, lastMovement = performance.now(), nextChunk = 0;
let queuedBytes = 0;
let ending = false, failure = "", complete = false, pending = Promise.resolve();
const notify = (kind, data = {}) => bridge.postMessage({id, kind, ...data});
function clean() {
    events.abort();
    clearInterval(watchdog);
    if (frames !== undefined) video.cancelVideoFrameCallback(frames);
    if (output) {
        try { audio.source.disconnect(output); } catch {}
        output.stream.getTracks().forEach(t => t.stop());
    }
    stream?.getTracks().forEach(t => t.stop());
    video.loop = originalLoop;
    video.muted = originalMuted;
    video.volume = originalVolume;
    video.playbackRate = originalRate;
    delete globalThis.leoRecording;
}
function stop(reason = "", natural = false) {
    if (ending) return;
    ending = true;
    failure = reason;
    complete = natural;
    if (recorder && recorder.state !== "inactive") recorder.stop();
    video.pause();
}
function asBase64(blob) {
    return new Promise((resolve, reject) => {
        const reader = new FileReader();
        reader.onload = () => resolve(reader.result.split(",")[1]);
        reader.onerror = () => reject(new Error("讀取影音片段失敗。"));
        reader.readAsDataURL(blob);
    });
}
const beginRecording = async () => {
try {
    // Start the audio graph and unlock playback in the trusted web button's click task.
    // Waiting for the seek first loses WebKit's transient user activation.
    const graphs = globalThis.leoAudioGraphs ||= new WeakMap();
    {
        audio = graphs.get(video);
        if (!audio) {
            const ctx = new AudioContext();
            const source = ctx.createMediaElementSource(video);
            const monitor = ctx.createGain();
            monitor.gain.value = mutedMonitor ? 0 : 1;
            source.connect(monitor); monitor.connect(ctx.destination);
            graphs.set(video, audio = {ctx, source, monitor});
        }
    }
    audio.monitor.gain.value = mutedMonitor ? 0 : 1;
    enableSound();
    const resume = audio ? audio.ctx.resume() : Promise.resolve();
    const play = video.play();
    let timer;
    try {
        await Promise.race([Promise.all([play, resume]), new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error("播放器未啟用音訊或未開始播放。")), 15000);
        })]);
    } finally { clearTimeout(timer); }
    video.pause();
    video.loop = false;
    video.playbackRate = 1;
    enableSound();
    if (video.currentTime !== 0 || video.ended) {
        await new Promise((resolve, reject) => {
            const timeout = setTimeout(() => { video.removeEventListener("seeked", done); reject(new Error("播放器無法回到片頭。")); }, 15000);
            function done() { clearTimeout(timeout); resolve(); }
            video.addEventListener("seeked", done, {once: true});
            video.currentTime = 0;
        });
    }
    if (!video.videoWidth || video.currentTime > 0.2) throw new Error("尚未讀到片頭畫面。請先播放幾秒再試。");
    {
        const canvas = document.createElement("canvas");
        canvas.width = video.videoWidth;
        canvas.height = video.videoHeight;
        const context = canvas.getContext("2d", {alpha:false});
        context.drawImage(video, 0, 0, canvas.width, canvas.height);
        context.getImageData(0, 0, 1, 1); // WebKit enforces the media origin policy.
        stream = canvas.captureStream(30);
        output = audio.ctx.createMediaStreamDestination();
        audio.source.connect(output);
        stream.addTrack(output.stream.getAudioTracks()[0]);
        function draw() {
            context.drawImage(video, 0, 0, canvas.width, canvas.height);
            frames = video.requestVideoFrameCallback(draw);
        }
        draw();
    }
    recorder = new MediaRecorder(stream, {mimeType:"video/mp4"});
    globalThis.leoRecording = {stop: () => stop(), setMonitor: value => { mutedMonitor = value; audio.monitor.gain.value = value ? 0 : 1; }};
    recorder.ondataavailable = event => {
        if (!event.data.size) return;
        const sizeBytes = event.data.size;
        if (queuedBytes + sizeBytes > 48 * 1024 * 1024) {
            failure = "磁碟寫入速度無法跟上錄製，已保留收到的片段。";
            stop(failure);
            return;
        }
        queuedBytes += sizeBytes;
        const at = clock();
        pending = pending.then(async () => {
            // Split unusually large timeslices before crossing the WK message bridge.
            const size = 512 * 1024;
            for (let off = 0; off < event.data.size; off += size) {
                const bytes = await asBase64(event.data.slice(off, off + size));
                await notify("chunk", {index: nextChunk++, bytes, at});
            }
        }).catch(error => { failure = String(error); stop(failure); })
          .finally(() => { queuedBytes -= sizeBytes; });
    };
    recorder.onerror = event => stop(event.error?.message || "影音編碼失敗。");
    recorder.onstop = async () => {
        const at = clock();
        await pending;
        clean();
        await notify("finish", {complete: complete && !failure, error: failure, at, duration});
    };
    listen("ended", () => stop("", true));
    listen("error", () => stop("主播放器回報播放失敗。"));
    listen("encrypted", () => stop("播放器已切換到受保護的媒體。"));
    let beforeSeek = 0;
    listen("timeupdate", () => { if (!video.seeking) beforeSeek = clock(); });
    listen("seeking", () => { if (Math.abs(clock() - beforeSeek) > 2) stop("播放位置已變動，僅保留已錄片段。"); });
    listen("ratechange", () => { if (video.playbackRate !== 1) stop("播放速度已變動。"); });
    for (const event of ["waiting", "pause"]) listen(event, () => {
        if (!ending && !video.ended && recorder.state === "recording") recorder.pause();
    });
    listen("volumechange", () => { if (!ending) enableSound(); });
    listen("playing", () => {
        if (!ending) enableSound();
        if (recorder.state === "paused") recorder.resume();
    });
    await notify("begin", {duration});
    recorder.start(1500);
    await video.play();
    let nextResume = 0;
    watchdog = setInterval(() => {
        if (!ending && !video.ended && video.paused && performance.now() > nextResume) {
            nextResume = performance.now() + 8000;
            video.play().catch(() => {});
        }
        if (clock() > lastPosition) { lastPosition = clock(); lastMovement = performance.now(); }
        else if (performance.now() - lastMovement > 90000) stop("播放器已停滯 90 秒。");
    }, 2000);
    return true;
} catch (error) {
    if (recorder && recorder.state !== "inactive") stop(String(error));
    else clean();
    throw error;
}
};

const button = document.createElement("button");
button.type = "button";
button.textContent = "確認開始影音錄製";
button.setAttribute("aria-label", button.textContent);
button.style.cssText = "position:fixed;inset:12px auto auto 50%;transform:translateX(-50%);z-index:2147483647;background:#202125;color:white;padding:14px 24px;border:2px solid white;border-radius:8px;font:600 16px system-ui;cursor:pointer";
document.documentElement.append(button);
return await new Promise((resolve, reject) => {
    function cancel() {
        button.remove();
        delete globalThis.leoRecording;
        reject(new Error("已取消開始錄製。"));
    }
    globalThis.leoRecording = {stop: cancel};
    button.addEventListener("click", event => {
        if (!event.isTrusted) return;
        event.preventDefault();
        event.stopPropagation();
        button.remove();
        beginRecording().then(resolve, reject);
    });
});
