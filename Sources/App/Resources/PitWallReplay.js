// Runs only in PitWall's isolated replay document. The subscription stays in Swift.
(() => {
    const video = document.querySelector("video");
    const notify = state => window.webkit.messageHandlers.replay.postMessage(state);
    let player;
    let generation = 0;
    let started = false;
    let closed = false;

    function stop() {
        closed = true;
        generation++;
        video.pause();
        player?.destroy().catch(() => {});
    }

    function fail() {
        if (closed) return;
        stop();
        notify("failed");
    }

    window.__pitWallStop = stop;
    window.__pitWallStart = async (url, muted, startTime, playing) => {
        try {
            video.muted = muted;
            video.disableRemotePlayback = true;
            shaka.polyfill.installAll();
            if (!shaka.Player.isBrowserSupported()) return fail();
            player = new shaka.Player();
            player.configure({mediaSource: {useSourceElements: false}});
            player.addEventListener("error", event => {
                if (event.detail.severity === shaka.util.Error.Severity.CRITICAL) fail();
            });
            video.addEventListener("error", fail);
            await player.attach(video, false);
            if (closed) return;
            await player.load(url, startTime);
            if (closed) return;
            if (playing) await video.play();
            else video.pause();
            if (closed) return;
            started = true;
            notify("ready");
        } catch { fail(); }
    };

    window.__pitWallReadVideoState = () => {
        if (closed || !started || !video.videoWidth || !Number.isFinite(video.currentTime)) return {found: false};
        const quality = video.getVideoPlaybackQuality?.();
        return {
            found: true, currentTime: video.currentTime, paused: video.paused, muted: video.muted,
            duration: Number.isFinite(video.duration) ? video.duration : null,
            seeking: video.seeking, buffering: !video.paused && video.readyState < 3,
            totalFrames: quality?.totalVideoFrames, droppedFrames: quality?.droppedVideoFrames
        };
    };

    function seek(time) {
        const range = player.seekRange();
        const target = Math.min(range.end, Math.max(range.start, time));
        if (!Number.isFinite(target) || range.end <= range.start) return null;
        video.currentTime = target;
        return target;
    }

    window.__pitWallSeekReplay = (_, time) => {
        generation++;
        return started && !closed && seek(time) !== null;
    };

    window.__pitWallSkipVerified = async seconds => {
        if (!started || closed || Math.abs(seconds) !== 10) return {ok: false, method: "unavailable"};
        const id = ++generation;
        const before = video.currentTime;
        const paused = video.paused;
        const target = seek(before + seconds);
        if (target === null) return {ok: false, method: "unavailable"};
        const start = performance.now();
        while (performance.now() - start < 5000) {
            await new Promise(resolve => setTimeout(resolve, 100));
            if (id !== generation) return {ok: false, method: "superseded"};
            const elapsed = (performance.now() - start) / 1000;
            const error = video.currentTime - target;
            if (!video.seeking && video.readyState >= (paused ? 2 : 3) &&
                error >= -0.35 && error <= (paused ? 0 : elapsed) + 0.35) {
                return {ok: true, method: "DASH", delta: video.currentTime - before};
            }
        }
        return {ok: false, method: "DASH", delta: video.currentTime - before};
    };
})();
