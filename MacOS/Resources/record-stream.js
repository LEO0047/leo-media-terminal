// Installed only when the user arms Capture and reloads the selected playback page.
// Store clear MP4 samples already accepted by the selected player's MediaSource.
(() => {
    const send = (kind, data = {}) => webkit.messageHandlers.recordMediaBuffers.postMessage({id: SESSION_ID, kind, ...data});
    function encodeChunk(part) {
        if (typeof part.toBase64 === "function") return part.toBase64();
        let binary = "";
        for (let i = 0; i < part.length; i += 32768) {
            binary += String.fromCharCode(...part.subarray(i, i + 32768));
        }
        return btoa(binary);
    }
    const associations = new WeakMap(), objectURLs = new Map(), tracks = new WeakMap();
    let owner, player, buttons, watch, expected = 0, previous = 0, lastMove = performance.now();
    let pending = Promise.resolve(), queuedBytes = 0, stopped = false, recording = false;
    let coverage = [], lastAdvance = 0, lastFrontier = 0;
    function updateCoverage() {
        if (!player) return 0;
        const now = player.buffered;
        let ranges = coverage.slice();
        for (let i=0; i<now.length; i++) ranges.push([now.start(i),now.end(i)]);
        ranges.sort((a,b)=>a[0]-b[0]);
        coverage=[];
        for (const range of ranges) {
            const last=coverage[coverage.length-1];
            if (last && range[0] <= last[1]+0.15) last[1]=Math.max(last[1],range[1]);
            else coverage.push(range.slice());
        }
        return coverage.length && coverage[0][0] < 2 ? coverage[0][1] : 0;
    }
    function playbackEnded() {
        const frontier=updateCoverage();
        if (expected && frontier >= expected-0.35) finish("",true);
        else if (recording) { player.currentTime=Math.max(0,frontier-1); player.play().catch(()=>{}); }
    }
    let monitorMuted = true;
    const sourceTypes = [window.MediaSource, window.ManagedMediaSource].filter(Boolean);
    if (!sourceTypes.length || !window.SourceBuffer) {
        window.addEventListener("DOMContentLoaded", () => send("unsupported",{}).catch(()=>{}), {once:true});
        return;
    }
    const isMediaSource = value => sourceTypes.some(t => value instanceof t);
    const oldCreate = URL.createObjectURL;
    URL.createObjectURL = function(value) {
        const url = oldCreate.apply(this, arguments);
        if (isMediaSource(value)) objectURLs.set(url, value);
        return url;
    };
    function belongs(v, media) {
        const candidates = [v.currentSrc, v.src, ...Array.from(v.querySelectorAll("source[src]"), s => s.src)];
        return v.srcObject === media || candidates.some(u => objectURLs.get(u) === media);
    }
    function choose(media) {
        if (stopped) return false;
        const vids = Array.from(document.querySelectorAll("video"));
        const area = v => { const r = v.getBoundingClientRect(); return r.width * r.height; };
        const main = vids.sort((a,b) => area(b)-area(a))[0];
        if (main && area(main) > 0 && belongs(main, media)) {
            if (main.mediaKeys || main.webkitKeys) { finish("此媒體受到保護。"); return false; }
            if (!owner) {
                owner = media; player = main; player.loop = false; player.muted = monitorMuted;
                player.addEventListener("encrypted", () => finish("此媒體受到保護。"), {once:true});
                player.addEventListener("ended", playbackEnded);
                player.addEventListener("error", () => finish("播放器回報播放失敗。"), {once:true});
            }
        }
        return owner === media;
    }
    function list(media) {
        if (!associations.has(media)) associations.set(media, []);
        return associations.get(media);
    }
    // SourceBuffer is scoped to a MediaSource. A separate ad player never shares its tracks.
    const patched = new Set();
    for (const type of sourceTypes) {
        let proto = type.prototype;
        while (proto && !Object.hasOwn(proto,"addSourceBuffer")) proto = Object.getPrototypeOf(proto);
        if (!proto || patched.has(proto)) continue;
        patched.add(proto);
        const add = proto.addSourceBuffer;
        proto.addSourceBuffer = function(mime) {
            const sb = add.apply(this, arguments);
            const items = list(this);
            const entry = {media:this, index:items.length, mime, sequence:0};
            items.push(entry); tracks.set(sb,entry);
            return sb;
        };
    }
    const append = SourceBuffer.prototype.appendBuffer;
    SourceBuffer.prototype.appendBuffer = function(input) {
        const result = append.apply(this, arguments);
        const entry = tracks.get(this);
        if (stopped || !entry || (owner && owner !== entry.media) || !choose(entry.media)) return result;
        try {
            const data = ArrayBuffer.isView(input)
                ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength) : new Uint8Array(input);
            if (!data.byteLength) return result;
            if (!/^(video|audio)\/mp4/i.test(entry.mime) || entry.index > 3) {
                finish("目前僅支援播放器接收的 MP4 影音軌。"); return result;
            }
            // Do not archive encrypted media. Initialization metadata fits before mdat.
            if (entry.sequence === 0 || (data.length > 8 && String.fromCharCode(...data.slice(4,8)) === "ftyp")) {
                const head = new TextDecoder("latin1").decode(data.slice(0, Math.min(data.length,262144)));
                if (/pssh|sinf|encv|enca/.test(head)) { finish("此媒體含加密軌。"); return result; }
            }
            if (queuedBytes + data.length > 48 * 1024 * 1024) { finish("外接碟寫入速度無法跟上播放器。"); return result; }
            const copy = data.slice();
            queuedBytes += copy.length;
            pending = pending.then(async () => {
                for (let off=0; off<copy.length; off+=512*1024) {
                    const part = copy.subarray(off,off+512*1024);
                    await send("samples",{track:entry.index,index:entry.sequence++,bytes:encodeChunk(part),at:player.currentTime});
                }
                queuedBytes -= copy.length;
            }).catch(e => finish(String(e)));
        } catch(e) { finish(String(e)); }
        return result;
    };
    function finish(error="",complete=false) {
        if (stopped) return;
        stopped=true; clearInterval(watch);
        buttons?.remove();
        player?.pause();
        pending.then(() => send("finish",{error,complete,duration:expected,at:player?.currentTime || 0})).catch(()=>{});
    }
    let autoTried = false, starting = false;
    function makeButton(v) {
        if (buttons || recording || !document.documentElement) return;
        buttons=document.createElement("button");
        buttons.textContent="確認開始影音錄製";
        buttons.style.cssText="position:fixed;inset:12px auto auto 50%;transform:translateX(-50%);z-index:2147483647;background:#202125;color:white;padding:14px 24px;border:2px solid white;border-radius:8px;font:600 16px system-ui;cursor:pointer";
        const startPlayback = async event=>{
            if (event && !event.isTrusted) return;
            event?.preventDefault();event?.stopPropagation();
            if (stopped || starting || recording) return;
            starting = true;
            try {
                expected=v.duration;
                if (!(expected > 0 && Number.isFinite(expected))) throw Error("播放器未提供片長。");
                v.muted=monitorMuted; v.loop=false; v.playbackRate=1;
                if (v.currentTime > 0.25) v.currentTime=0;
                await v.play();
                recording=true;
                buttons.remove();
                await send("begin",{duration:expected});
                lastMove=performance.now();
            } catch(e){ if (event || e.name!=="NotAllowedError") finish(String(e)); }
            finally { starting=false; }
        };
        buttons.onclick=startPlayback;
        document.documentElement.append(buttons);
        if (monitorMuted && !autoTried) { autoTried=true; startPlayback(null); }
    }
    function setMonitor(value) {
        monitorMuted = value;
        for (const media of document.querySelectorAll("video,audio")) media.muted = value;
    }
    // Only stop / monitor are exposed to the app. No file paths, credentials or network operations.
    globalThis.leoStreamCapture = {stop:()=>finish(),setMonitor};
    const opened=performance.now();
    let nextResume = 0, nextStatus = 0;
    watch=setInterval(()=>{
        if (stopped) return;
        if (!player) {
            for (const media of objectURLs.values()) if (choose(media)) break;
        }
        if (player && player.duration > 0 && Number.isFinite(player.duration)) {
            const frontier=updateCoverage();
            makeButton(player);
            if (player.muted !== monitorMuted) player.muted=monitorMuted;
            if (recording) {
                if (performance.now() > nextStatus) {
                    nextStatus=performance.now()+2000; send("position",{at:player.currentTime,covered:frontier}).catch(()=>{});
                }
                if (frontier>lastFrontier || Math.abs(player.currentTime-previous)>0.2) {
                    lastMove=performance.now(); previous=player.currentTime; lastFrontier=frontier;
                }
                else if (performance.now()-lastMove>90000) return finish("播放器已停滯 90 秒。");
                if (player.paused && !player.ended && performance.now()>nextResume) {
                    nextResume=performance.now()+8000;player.play().catch(()=>{});
                }
                // Raw source timestamps are preserved. Only advance inside ranges the player
                // has already accepted, and return to the first gap after any external seek.
                const now=performance.now();
                if (!player.seeking && now-lastAdvance>4000 && queuedBytes<4*1024*1024) {
                    if (player.currentTime>frontier+2 || (!monitorMuted && player.ended && frontier<expected-0.35)) {
                        lastAdvance=now;player.currentTime=Math.max(0,frontier-1.5);
                    } else if (monitorMuted && frontier-player.currentTime>16) {
                        lastAdvance=now;player.currentTime=Math.max(0,Math.min(frontier,expected)-3);
                    }
                }
                if (player.ended) playbackEnded();
            }
        } else if(performance.now()-opened>30000) {
            clearInterval(watch); stopped=true;
            send("unsupported",{}).catch(()=>{});
        }
    },500);
})();
