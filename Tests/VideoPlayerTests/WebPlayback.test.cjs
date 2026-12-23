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
    const window = { location: { href: 'test' } };
    const document = {
        head: { appendChild() {} }, createElement: () => ({}),
        getElementById: () => null, addEventListener() {},
        querySelectorAll(selector) {
            if (selector === '*') scans++;
            return selector === 'video' && video.isConnected ? [video] : [];
        }
    };
    new Function('window', 'document', 'performance', source)(window, document, { now: () => now });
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
