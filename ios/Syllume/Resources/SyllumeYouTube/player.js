// The native command revision travels with every sample, so delayed play events cannot undo pause.
let player, ready = false, wants = false, revision = -1, awaiting = false, pendingSeek = null;
let attempts = 0, lastCommand = 0, stopped = false;
let seekRevision = initialSeek || null;
let idleCue = startSeconds > 0, awaitingCueClock = idleCue;
const emit = (type, extra = {}) => window.webkit.messageHandlers.youtube.postMessage({ type, session, ...extra });
let waitingForVisibleCommand = true;
let lastVisibilityRequest = -Infinity;
const canPlay = () => wants && !document.hidden && !waitingForVisibleCommand;
const requestVisibleCommand = () => {
    const now = performance.now();
    if (now - lastVisibilityRequest < 750) return;
    lastVisibilityRequest = now;
    emit('visible');
};
const applyPlayback = () => {
    if (!ready || stopped || revision < 0) return;
    lastCommand = performance.now(); attempts++;
    if (canPlay()) { idleCue = false; player.playVideo(); }
    else if (!idleCue) player.pauseVideo();
};
const applySeek = ({ time, command }) => {
    idleCue = false; awaitingCueClock = false;
    player.seekTo(time, true);
    seekRevision = command;
    if (!canPlay()) {
        awaiting = true; attempts = 0;
        applyPlayback();
    }
};
const snapshot = () => {
    if (stopped || document.hidden) return;
    if (waitingForVisibleCommand) {
        // The native viewport can still be transitioning when the document first becomes visible.
        requestVisibleCommand();
        return;
    }
    if (!ready) return;
    const state = player.getPlayerState(), data = player.getVideoData() || {};
    if (awaiting && ((wants && state === 1) || (!wants && [-1, 0, 2, 5].includes(state)))) awaiting = false;
    else if (awaiting && performance.now() - lastCommand >= 750 && attempts < 4) applyPlayback();
    if (!awaiting && (state === 1 || state === 2)) wants = state === 1;
    const time = player.getCurrentTime() || 0;
    // A cue may report zero before any media is loaded. Only actual media can replace the retained clock.
    if (awaitingCueClock) {
        if (state !== 1 && state !== 2 || time <= 0) return;
        idleCue = false; awaitingCueClock = false;
    }
    emit('snapshot', { videoID: data.video_id || videoID, commandRevision: revision, seekRevision, state,
        time, duration: player.getDuration() || 0,
        title: data.title || '', author: data.author || '' });
};
window.FoliaYouTube = {
    setPlayback(value, command) {
        if (stopped || !Number.isSafeInteger(command) || command < revision) return;
        revision = command; wants = !!value; waitingForVisibleCommand = document.hidden;
        awaiting = true; attempts = 0; applyPlayback();
    },
    seek(time, command) {
        if (stopped) return;
        const request = { time, command };
        if (ready) applySeek(request);
        else pendingSeek = request;
    },
    stop() {
        if (stopped) return;
        stopped = true; wants = false; ready = false;
        clearTimeout(timeout); clearInterval(timer); player?.destroy();
    },
};
const timeout = setTimeout(() => emit('error', { code: -1 }), 25000);
const finishReady = () => {
    ready = true; clearTimeout(timeout);
    if (pendingSeek !== null) { applySeek(pendingSeek); pendingSeek = null; }
    applyPlayback(); snapshot();
};
window.onYouTubeIframeAPIReady = () => {
    if (stopped) return;
    player = new YT.Player('player', { width: '100%', height: '100%', ...(startSeconds > 0 ? {} : { videoId: videoID }),
        playerVars: { playsinline: 1, controls: 1, autoplay: 0, origin, widget_referrer: origin },
        events: {
            onReady() {
                if (stopped) return;
                if (startSeconds > 0) player.cueVideoById({ videoId: videoID, startSeconds });
                else finishReady();
            },
            onStateChange(event) {
                if (stopped) return;
                if (!ready && startSeconds > 0 && event.data === 5) finishReady();
                else snapshot();
            },
            onAutoplayBlocked() {
                if (stopped || !canPlay()) return;
                awaiting = false; wants = false; emit('blocked', { commandRevision: revision });
            },
            onError(e) { if (!stopped) emit('error', { code: e.data }); },
        } });
};
const timer = setInterval(snapshot, 250);
document.addEventListener('visibilitychange', () => {
    if (stopped) return;
    if (document.hidden) {
        waitingForVisibleCommand = true;
        lastVisibilityRequest = -Infinity;
        if (ready) player.pauseVideo();
    } else if (waitingForVisibleCommand) {
        // Native still owns the intent and checks that the player is actually onscreen.
        requestVisibleCommand();
    }
});
emit('loaded');
