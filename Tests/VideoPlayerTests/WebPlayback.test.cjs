// Run with node --test Tests/VideoPlayerTests/WebPlayback.test.cjs
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');

// Exercise the same injected script WebKit receives, including Swift string escaping.
const wrapper = readFileSync(join(__dirname, '../../Sources/VideoPlayer/F1WebViewWrapper.swift'), 'utf8');
const source = wrapper.split('let source = """')[1].split('"""')[0].replaceAll('\\\\', '\\');

function player() {
    let now = 0;
    let scans = 0;
    const video = {
        currentTime: 467.04, readyState: 4, duration: 7200, paused: false,
        muted: false, isConnected: true,
        getBoundingClientRect: () => ({ width: 100, height: 80 }),
        getVideoPlaybackQuality: () => ({ totalVideoFrames: 712, droppedVideoFrames: 4 })
    };
    video.dispatchEvent = () => {};
    const window = { location: { href: 'test' } };
    const document = {
        head: { appendChild() {} }, createElement: () => ({}),
        getElementById: () => null, addEventListener() {},
        querySelectorAll(selector) {
            if (selector === '*') scans++;
            return selector === 'video' && video.isConnected ? [video] : [];
        }
    };
    new Function('window', 'document', 'performance', 'setTimeout', 'KeyboardEvent', 'MouseEvent', source)(
        window, document, { now: () => now }, (fn, ms) => { now += ms; fn(); },
        class { constructor(type, options) { this.type = type; this.key = options.key; } },
        class { constructor(type, options) { this.type = type; Object.assign(this, options); } }
    );
    return { window, video, read: window.__pitWallReadVideoState,
        advance: () => { now += 500; }, scans: () => scans };
}

test('translate replay seeks and tolerate a missing player label', () => {
    const { window, video, read, advance } = player();
    let label = 1565;
    window.__pitWallReadPlayerUITime = () => label;
    assert.equal(read().currentTime, 1565);
    assert.equal(window.__pitWallMediaTarget(video, 1575), 477.04);
    label = null;
    advance();
    video.currentTime += 0.5;
    assert.equal(read().currentTime, 1565.5);
    label = 2151;
    assert.equal(read().currentTime, 2151);
    assert.equal(window.__pitWallMediaTarget(video, 1), null);
});

test('avoid redundant scans and distinguish seeking from buffering', () => {
    const { video, read, advance, scans } = player();
    for (let i = 0; i < 8; i++) {
        assert.equal(read().droppedFrames, 4);
        advance();
    }
    assert.equal(scans(), 1);
    video.readyState = 2;
    assert.equal(read().buffering, true);
    video.seeking = true;
    assert.equal(read().seeking, true);
    assert.equal(read().buffering, false);
    video.isConnected = false;
    assert.equal(read().found, false);
});

test('ten-second skips use the media clock and preserve pause through repeated presses', () => {
    const { window, video, read } = player();
    video.paused = true;
    window.__pitWallReadPlayerUITime = () => 1565;
    assert.equal(window.__pitWallSkip(-10), true);
    assert.equal(read().currentTime, 1555);
    assert.equal(window.__pitWallSkip(-10), true);
    assert.equal(read().currentTime, 1545);
    assert.equal(window.__pitWallSkip(10), true);
    assert.equal(video.currentTime, 457.04);
    assert.equal(video.paused, true);
});

test('skip respects replay boundaries and live seekable ranges', () => {
    const { window, video } = player();
    video.currentTime = 3;
    assert.equal(window.__pitWallSkip(-10), true);
    assert.equal(video.currentTime, 0);
    assert.equal(window.__pitWallSkip(-10), false);
    video.currentTime = video.duration - 3;
    assert.equal(window.__pitWallSkip(10), true);
    assert.equal(video.currentTime, video.duration);
    video.duration = Infinity;
    video.currentTime = 98;
    video.seekable = { length: 1, start: () => 95, end: () => 100 };
    assert.equal(window.__pitWallSkip(10), true);
    assert.equal(video.currentTime, 100);
    assert.equal(window.__pitWallSkip(-10), true);
    assert.equal(video.currentTime, 95);
    video.isConnected = false;
    assert.equal(window.__pitWallSkip(10), false);
});

test('managed replay uses player buttons instead of assigning currentTime', async () => {
    const { window, video } = player();
    let display = 2511;
    window.__pitWallReadPlayerUITime = () => display;
    const buttons = [-10, 10].map(seconds => ({
        getAttribute: key => key === 'aria-label' ? (seconds < 0 ? 'Rewind 10 seconds' : 'Forward 10 seconds') : null,
        click: () => { display += seconds; }
    }));
    window.__pitWallCollectElements = selector => selector === 'video' ? [video] : buttons;
    for (const seconds of [10, -10]) {
        assert.deepEqual(await window.__pitWallSkipVerified(seconds),
            { ok: true, method: 'player button', delta: seconds });
        assert.equal(video.currentTime, 467.04);
    }
});

test('unchanged player label rejects an apparent media seek', async () => {
    const { window } = player();
    window.__pitWallReadPlayerUITime = () => 2511;
    assert.deepEqual(await window.__pitWallSkipVerified(10), { ok: false, method: 'media', delta: 0 });
});

test('F1 TV receives the shortcut before any media seek', async () => {
    const { window, video } = player();
    let display = 2511;
    window.location.hostname = 'f1tv.formula1.com';
    window.__pitWallReadPlayerUITime = () => display;
    Object.defineProperty(video, 'currentTime', { get: () => 467, set: () => assert.fail('raw seek') });
    video.dispatchEvent = e => {
        if (e.type === 'keydown' && e.key === 'ArrowLeft') display -= 10;
    };
    assert.deepEqual(await window.__pitWallSkipVerified(-10),
        { ok: true, method: 'player key', delta: -10 });
});

test('a delayed F1 TV shortcut does not cause a second seek while buffering', async () => {
    const { window, video } = player();
    window.location.hostname = 'f1tv.formula1.com';
    let reads = 0, keys = 0;
    video.dispatchEvent = event => {
        if (event.type === 'keydown') {
            keys++;
            video.seeking = true;
        }
    };
    window.__pitWallReadPlayerUITime = () => {
        if (++reads < 12) return 921;
        video.seeking = false;
        return 931;
    };
    const result = await window.__pitWallSkipVerified(10);
    assert.equal(keys, 1);
    assert.equal(result.ok, true);
    assert.equal(video.currentTime, 467.04);
});

test('an ignored key can use a control that appears after the player wakes up', async () => {
    const { window, video } = player();
    window.location.hostname = 'f1tv.formula1.com';
    let revealed = false, display = 957;
    video.dispatchEvent = event => { if (event.type === 'keydown') revealed = true; };
    window.__pitWallReadPlayerUITime = () => display;
    const forward = {
        getAttribute: key => key === 'title' ? 'Forward 10s' : null,
        click: () => { display += 10; }
    };
    window.__pitWallCollectElements = selector => selector === 'video' ? [video] : revealed ? [forward] : [];
    const result = await window.__pitWallSkipVerified(10);
    assert.equal(result.ok, true);
    assert.equal(display, 967);
    assert.equal(video.currentTime, 467.04);
});

test('the player owning the video controls both replay skips and absolute sync', async () => {
    const { window, video, read } = player();
    window.location.hostname = 'f1tv.formula1.com';
    let time = 2784.5;
    window.player = {
        getVideoElement: () => video,
        getCurrentTime: () => time,
        getDuration: () => 7200,
        seek: target => { time = target; return true; }
    };
    window.__pitWallReadPlayerUITime = () => 2784;
    assert.deepEqual(await window.__pitWallSkipVerified(10), { ok: true, method: 'player api', delta: 10 });
    assert.equal(read().currentTime, 2794.5);
    assert.equal(window.__pitWallSeekReplay(video, 355, null), 'player api');
    assert.equal(time, 355);
    assert.equal(video.currentTime, 467.04);
});

test('registered media session seeks work both ways and unregister cleanly', async () => {
    const { window } = player();
    window.location.hostname = 'f1tv.formula1.com';
    const controls = wrapper.split('let controls = """')[1].split('"""')[0];
    const native = new Map();
    const mediaSession = { setActionHandler: (key, value) => native.set(key, value) };
    new Function('window', 'navigator', controls)(window, { mediaSession });
    let time = 2784;
    window.__pitWallReadPlayerUITime = () => time;
    const seek = ({seekTime}) => { time = seekTime; };
    mediaSession.setActionHandler('seekto', seek);
    assert.equal(native.get('seekto'), seek);
    assert.equal((await window.__pitWallSkipVerified(-10)).method, 'session seekto');
    assert.equal(time, 2774);
    mediaSession.setActionHandler('seekto', null);
    mediaSession.setActionHandler('seekforward', ({seekOffset}) => { time += seekOffset; });
    assert.equal((await window.__pitWallSkipVerified(10)).method, 'session seekforward');
    assert.equal(time, 2784);
    assert.equal(window.__pitWallMediaCommand(123, null), null);
});

test('an ignored F1 TV key never triggers a raw seek or counts normal playback as a skip', async () => {
    const { window, video } = player();
    window.location.hostname = 'f1tv.formula1.com';
    video.dispatchEvent = () => {};
    let time = 2784;
    window.__pitWallReadPlayerUITime = () => Math.floor(time += 0.25);
    const result = await window.__pitWallSkipVerified(10);
    assert.equal(result.ok, false);
    assert.equal(result.method, 'player key');
    assert.equal(video.currentTime, 467.04);
});

test('a percentage slider must match the current replay clock before seeking', async () => {
    const { window, video } = player();
    window.location.hostname = 'f1tv.formula1.com';
    window.__pitWallReadPlayerUITime = () => 1800;
    const slider = {
        tagName: 'DIV',
        getAttribute: name => ({ 'aria-valuemax': '100', 'aria-valuenow': '25', 'aria-label': 'Seek' })[name],
        getBoundingClientRect: () => ({ width: 720, height: 20, left: 0, top: 0 }),
        dispatchEvent: event => { assert.equal(event.clientX, 181); }
    };
    window.__pitWallCollectElements = selector => selector === 'video' ? [video] : [slider];
    assert.equal(window.__pitWallSeekReplay(video, 1810, null, 1000), null);
    assert.equal(window.__pitWallSeekReplay(video, 1810, null, 1800), 'player slider');
});
