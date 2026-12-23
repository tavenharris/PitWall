const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(require.resolve('../../Sources/App/Resources/PitWallReplay.js'), 'utf8');

function surface({ supported = true, rejectLoad = false } = {}) {
    const events = [];
    const video = {
        paused: true, currentTime: 0, duration: 100, videoWidth: 1920, readyState: 4,
        play() { this.paused = false; },
        pause() { this.paused = true; },
        addEventListener() {}
    };
    class Player {
        static isBrowserSupported() { return supported; }
        configure() {}
        addEventListener() {}
        attach() {}
        async load(url, start) {
            if (rejectLoad) throw Error('unsupported');
            video.currentTime = start;
        }
        seekRange() { return {start: 0, end: 100}; }
        async destroy() {}
    }
    const window = { webkit: {messageHandlers: {replay: {postMessage: x => events.push(x)}}} };
    let now = 0;
    vm.runInNewContext(source, {
        window, document: {querySelector: () => video},
        shaka: {Player, polyfill: {installAll() {}}},
        performance: {now: () => now},
        setTimeout: (callback, delay) => { now += delay; queueMicrotask(callback); }
    });
    return {window, video, events};
}

test('DASH starts muted at the master time and skips without resuming a paused camera', async () => {
    const {window, video, events} = surface();
    await window.__pitWallStart('https://example.invalid/feed.mpd', true, 40, false);
    assert.deepEqual(events, ['ready']);
    assert.equal(window.__pitWallReadVideoState().muted, true);
    assert.equal((await window.__pitWallSkipVerified(-10)).ok, true);
    assert.equal(video.currentTime, 30);
    assert.equal(video.paused, true);
    window.__pitWallSeekReplay(video, 95);
    video.play();
    assert.equal((await window.__pitWallSkipVerified(10)).ok, true);
    assert.equal(video.currentTime, 100);
    assert.equal(video.paused, false);
    window.__pitWallStop();
    assert.equal(window.__pitWallReadVideoState().found, false);
});

test('DASH never confirms a discarded seek', async () => {
    const {window, video} = surface();
    await window.__pitWallStart('https://example.invalid/feed.mpd', false, 40, true);
    Object.defineProperty(video, 'currentTime', {get: () => 40, set() {}});
    assert.equal((await window.__pitWallSkipVerified(10)).ok, false);
});

test('unsupported browser and rejected manifest each signal one fallback', async () => {
    for (const options of [{supported: false}, {rejectLoad: true}]) {
        const {window, events} = surface(options);
        await window.__pitWallStart('https://example.invalid/feed.mpd', false, 0, true);
        assert.deepEqual(events, ['failed']);
        assert.equal(window.__pitWallReadVideoState().found, false);
    }
});
