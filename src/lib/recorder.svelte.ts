// NOTE: On macOS 14+ in the Tauri desktop app, recording uses Apple's native
// ScreenCaptureKit + AVAssetWriter backend (src-tauri/native/screen_recorder.swift)
// for true 2x Retina capture, single-pass hardware H.264/HEVC encoding, and GPU
// webcam compositing. Browser mode and older OSes fall back to WebRTC MediaRecorder.

import { logger } from './logger';
import { appState, isTauri } from './state.svelte';
import { blobStore } from './blobStore';
import { tauriInvoke } from './tauri';

let mediaRecorder: MediaRecorder | null = null;
let audioRecorder: MediaRecorder | null = null;
let screenStream: MediaStream | null = null;
let audioStream: MediaStream | null = null;
let chunkIndex = 0;
let sessionId = '';

// Native ScreenCaptureKit recorder state (Tauri macOS 14+)
let usingNativeRecorder = false;
let nativeStoppedUnlisten: (() => void) | null = null;
let nativeSupportedCache: boolean | null = null;
/** Monotonic generation token to invalidate in-flight startups on cancel or new start */
let recordingGeneration = 0;
let lastCancelledGeneration = 0;
/** Serial promise queue so native pause/resume IPC calls always execute in submission order */
let nativeControlQueue: Promise<void> = Promise.resolve();

// Canvas compositor for webcam overlay / region crop in WebRTC fallback
let compositorCanvas: HTMLCanvasElement | null = null;
let compositorCtx: CanvasRenderingContext2D | null = null;
let screenVideoEl: HTMLVideoElement | null = null;
let webcamVideoEl: HTMLVideoElement | null = null;
let compositorFrameId = 0;

// Region capture state
let regionRect: RegionRect | null = null;
let regionResolve: ((rect: RegionRect | null) => void) | null = null;

// Browser mode: collect chunks in memory
let recordedChunks: Blob[] = [];
let audioChunks: Blob[] = [];

interface NativeAudioInput {
	id: string;
	label: string;
	isDefault: boolean;
}

interface CapturePickResult {
	ok: boolean;
	cancelled: boolean;
	width?: number;
	height?: number;
	scaleFactor?: number;
	screenshotDataUrl?: string;
	error?: string;
}

interface NativeStartResult {
	ok: boolean;
	width?: number;
	height?: number;
	fps?: number;
	codec?: string;
	webcamActive?: boolean;
	error?: string;
}

export function generateSessionId(): string {
	return `rec-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
}

export function selectVideoMimeType(): string {
	if (typeof MediaRecorder === 'undefined') return '';
	const candidates = [
		'video/webm;codecs=vp9,opus',
		'video/webm;codecs=h264,opus',
		'video/webm;codecs=vp8,opus',
		'video/webm'
	];
	for (const candidate of candidates) {
		if (MediaRecorder.isTypeSupported(candidate)) return candidate;
	}
	return '';
}

/** Choose the preview player MIME type based on the recorded file extension. */
export function recordingMimeTypeFromPath(path: string): string {
	return path.toLowerCase().endsWith('.mp4') ? 'video/mp4' : 'video/webm';
}

export type CaptureMode = 'fullscreen' | 'window' | 'region';
export type RegionRect = { x: number; y: number; width: number; height: number };

/** Map app capture mode to a displaySurface hint for getDisplayMedia's picker UI */
export function captureModeToDisplaySurface(mode: CaptureMode): string {
	// 'region' captures a full monitor first, then crops via canvas
	return mode === 'window' ? 'window' : 'monitor';
}

/**
 * Compute the centered `object-fit: contain` rectangle of an image inside a container.
 * Prevents stretching wide/ultrawide monitor previews inside smaller windows.
 */
export function computeContainedImageRect(
	containerW: number,
	containerH: number,
	imageW: number,
	imageH: number
): RegionRect {
	if (containerW <= 0 || containerH <= 0 || imageW <= 0 || imageH <= 0) {
		return { x: 0, y: 0, width: 0, height: 0 };
	}
	const scale = Math.min(containerW / imageW, containerH / imageH);
	const width = imageW * scale;
	const height = imageH * scale;
	return {
		x: (containerW - width) / 2,
		y: (containerH - height) / 2,
		width,
		height
	};
}

async function isNativeCaptureSupported(): Promise<boolean> {
	if (!isTauri()) return false;
	if (nativeSupportedCache !== null) return nativeSupportedCache;
	try {
		nativeSupportedCache = await tauriInvoke<boolean>('native_capture_supported');
	} catch {
		nativeSupportedCache = false;
	}
	return nativeSupportedCache;
}

function enqueueNativeControl(
	action: 'pause' | 'resume',
	command: 'native_pause_recording' | 'native_resume_recording'
): void {
	const gen = recordingGeneration;
	nativeControlQueue = nativeControlQueue
		.then(async () => {
			if (!usingNativeRecorder || gen !== recordingGeneration) return;
			const applied = await tauriInvoke<boolean>(command);
			if (!applied) {
				logger.warn('record', `Native ${action} was ignored by backend (not in expected state)`);
			}
		})
		.catch((err) => {
			logger.warn('record', `Native ${action} failed`, err);
		});
}

/** Live-update webcam overlay corner during a native macOS recording. */
export function syncNativeWebcamPosition(position: 'bottom-left' | 'bottom-right'): void {
	if (!usingNativeRecorder) return;
	tauriInvoke('native_set_webcam_position', { position }).catch(() => {});
}

/* v8 ignore start -- Native macOS & WebRTC recording require desktop/browser runtime */
async function startNativeRecording(
	captureMode: CaptureMode,
	audioDeviceId: string | undefined,
	webcamEnabled: boolean | undefined,
	gen: number
): Promise<boolean> {
	const isStale = () => gen !== recordingGeneration;
	usingNativeRecorder = true;
	logger.recordingStart(`native:${captureMode}`);

	const picked = await tauriInvoke<CapturePickResult>('native_pick_capture_source', {
		mode: captureMode,
		captureScreenshot: captureMode === 'region'
	});

	if (isStale()) return false;

	if (picked.cancelled) {
		cleanup();
		appState.recordingState = 'ready';
		return false;
	}

	logger.info(
		'record',
		`Native source picked: ${picked.width}x${picked.height} (${picked.scaleFactor ?? 1}x)`
	);

	let selectedRegion: RegionRect | null = null;
	if (captureMode === 'region') {
		if (!picked.screenshotDataUrl) {
			throw new Error('Failed to capture screenshot for region selection');
		}
		appState.regionScreenshot = picked.screenshotDataUrl;
		appState.regionSourceWidth = picked.width ?? 0;
		appState.regionSourceHeight = picked.height ?? 0;
		appState.recordingState = 'selecting-region';

		selectedRegion = await new Promise<RegionRect | null>((resolve) => {
			regionResolve = resolve;
		});
		if (isStale()) return false;

		regionResolve = null;
		appState.regionScreenshot = '';
		appState.regionSourceWidth = 0;
		appState.regionSourceHeight = 0;
		await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
		if (isStale()) return false;

		if (!selectedRegion) {
			cleanup();
			appState.recordingState = 'ready';
			return false;
		}
	}

	// Listen for external stop (user closes recorded window or clicks macOS Stop Sharing)
	const { listen } = await import('@tauri-apps/api/event');
	const unlisten = await listen<string>('native-recording-stopped', (event) => {
		if (gen !== recordingGeneration) return;
		logger.warn('record', `Native screen stream ended externally: ${event.payload}`);
		cancelRecording();
		appState.recordingState = 'ready';
		appState.errorMessage = 'Screen sharing was stopped';
	});
	if (isStale()) {
		unlisten();
		return false;
	}
	nativeStoppedUnlisten = unlisten;

	const webcamPosition = appState.config.preferences.webcam_position ?? 'bottom-right';
	const result = await tauriInvoke<NativeStartResult>('native_start_recording', {
		sessionId,
		audioDeviceId: audioDeviceId || null,
		webcamEnabled: !!webcamEnabled,
		webcamPosition,
		regionRect: selectedRegion
	});

	if (isStale()) {
		// Only cancel the backend if no newer recording has started since this one was cancelled.
		if (recordingGeneration === lastCancelledGeneration) {
			tauriInvoke('native_cancel_recording').catch(() => {});
		}
		return false;
	}

	logger.info(
		'record',
		`Native capture started: ${result.width}x${result.height} @ ${result.fps}fps (${result.codec}), webcam=${result.webcamActive}`
	);

	// Best-effort live preview bubble in app UI when webcam overlay is active
	if (webcamEnabled && result.webcamActive) {
		const previewStream = await getWebcamStream();
		if (isStale()) {
			previewStream?.getTracks().forEach((t) => t.stop());
			return false;
		}
		if (previewStream) {
			const videoEl = document.createElement('video');
			videoEl.srcObject = previewStream;
			videoEl.muted = true;
			await videoEl.play().catch(() => {});
			if (isStale()) {
				videoEl.pause();
				videoEl.srcObject = null;
				previewStream.getTracks().forEach((t) => t.stop());
				return false;
			}
			appState.webcamStream = previewStream;
			webcamVideoEl = videoEl;
			appState.webcamVideoEl = webcamVideoEl;
		}
	}

	return !isStale();
}

/**
 * Start a recording session. Returns `true` if recording started, or `false` if the user
 * cancelled the screen/region picker.
 */
export async function startRecording(
	captureMode: CaptureMode,
	audioDeviceId?: string,
	webcamEnabled?: boolean
): Promise<boolean> {
	const gen = ++recordingGeneration;
	sessionId = generateSessionId();
	chunkIndex = 0;
	recordedChunks = [];
	audioChunks = [];
	usingNativeRecorder = false;

	if (await isNativeCaptureSupported()) {
		if (gen !== recordingGeneration) return false;
		try {
			return await startNativeRecording(captureMode, audioDeviceId, webcamEnabled, gen);
		} catch (err) {
			if (gen !== recordingGeneration) {
				return false;
			}
			cleanup();
			throw err;
		}
	}

	let tauriWindow: Awaited<ReturnType<typeof import('@tauri-apps/api/window').getCurrentWindow>> | null = null;
	try {
		if (!navigator.mediaDevices?.getDisplayMedia) {
			throw new Error(
				'Screen capture is not supported in this environment. ' +
					'Use browser mode (open in Chrome) or the Tauri desktop app.'
			);
		}

		// Request screen capture — displaySurface hints Chrome to pre-select the matching picker tab
		const displayMediaOptions: DisplayMediaStreamOptions = {
			video: {
				displaySurface: captureModeToDisplaySurface(captureMode),
				frameRate: { ideal: 30 }
			} as MediaTrackConstraints,
			audio: false
		};

		logger.recordingStart(captureMode);

		// Call getDisplayMedia first to preserve user gesture, then minimize.
		// macOS's picker shows a live preview that updates when the window minimizes.
		const displayPromise = navigator.mediaDevices.getDisplayMedia(displayMediaOptions);

		if (isTauri() && captureMode !== 'window') {
			try {
				const { getCurrentWindow } = await import('@tauri-apps/api/window');
				tauriWindow = getCurrentWindow();
				await tauriWindow.minimize();
			} catch (err) { logger.warn('record', 'Failed to minimize window for screen picker', err); }
		}

		screenStream = await displayPromise;

		if (tauriWindow) {
			try {
				await tauriWindow.unminimize();
				await tauriWindow.setFocus();
			} catch (err) { logger.warn('record', 'Failed to restore window after screen selection', err); }
		}

		logger.info('record', `Screen stream: ${screenStream.getVideoTracks()[0]?.label}`);

		// Stop recording if screen sharing ends externally (e.g. user clicks OS "Stop Sharing")
		screenStream.getVideoTracks()[0]?.addEventListener('ended', () => {
			logger.warn('record', 'Screen track ended externally');
			cancelRecording();
			appState.recordingState = 'ready';
			appState.errorMessage = 'Screen sharing was stopped';
		});

		// Region mode: grab a frame for the selection overlay, then wait for user to draw a rectangle
		if (captureMode === 'region') {
			const track = screenStream.getVideoTracks()[0];
			const settings = track.getSettings();

			const tmpVideo = document.createElement('video');
			tmpVideo.srcObject = screenStream;
			tmpVideo.muted = true;
			await tmpVideo.play();
			// Wait for decoded dimensions so snapshot matches the real stream size
			await new Promise<void>((resolve) => {
				if (tmpVideo.videoWidth > 0) { resolve(); return; }
				tmpVideo.addEventListener('loadeddata', () => resolve(), { once: true });
			});
			await new Promise((r) => requestAnimationFrame(r));

			const frameW = tmpVideo.videoWidth || settings.width || 1920;
			const frameH = tmpVideo.videoHeight || settings.height || 1080;

			const tmpCanvas = document.createElement('canvas');
			tmpCanvas.width = frameW;
			tmpCanvas.height = frameH;
			const tmpCtx = tmpCanvas.getContext('2d');
			if (!tmpCtx) throw new Error('Failed to create canvas context for region screenshot');
			tmpCtx.drawImage(tmpVideo, 0, 0, frameW, frameH);
			tmpVideo.pause();
			tmpVideo.srcObject = null;

			appState.regionScreenshot = tmpCanvas.toDataURL('image/jpeg', 0.85);
			appState.regionSourceWidth = frameW;
			appState.regionSourceHeight = frameH;
			appState.recordingState = 'selecting-region';

			// Wait for user to draw a selection rectangle (resolved by confirmRegionSelection)
			const selectedRegion = await new Promise<RegionRect | null>((resolve) => {
				regionResolve = resolve;
			});
			regionResolve = null;
			appState.regionScreenshot = '';
			appState.regionSourceWidth = 0;
			appState.regionSourceHeight = 0;
			// Wait for the overlay to leave the screen before the compositor starts
			await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));

			if (!selectedRegion) {
				// User cancelled region selection — not an error, just reset
				cleanup();
				appState.recordingState = 'ready';
				return false;
			}
			regionRect = selectedRegion;
		}

		// Request microphone audio
		const audioConstraints: MediaStreamConstraints = {
			audio: audioDeviceId ? { deviceId: { exact: audioDeviceId } } : true,
			video: false
		};

		audioStream = await navigator.mediaDevices.getUserMedia(audioConstraints);
		logger.info('record', `Audio stream: ${audioStream.getAudioTracks()[0]?.label}`);

		// Get webcam stream if enabled
		if (webcamEnabled) {
			appState.webcamStream = await getWebcamStream();
		}

		// Determine video tracks: use canvas compositor if webcam overlay or region crop is active
		let videoTracks: MediaStreamTrack[];

		if ((appState.webcamStream || regionRect) && screenStream) {
			// Set up canvas compositor for region cropping and/or webcam overlay
			const screenTrack = screenStream.getVideoTracks()[0];
			const settings = screenTrack.getSettings();
			const canvasW = settings.width || 1920;
			const canvasH = settings.height || 1080;

			compositorCanvas = document.createElement('canvas');
			compositorCanvas.width = canvasW;
			compositorCanvas.height = canvasH;
			compositorCtx = compositorCanvas.getContext('2d', { alpha: false, desynchronized: true });
			if (!compositorCtx) {
				throw new Error('Failed to create 2D canvas context for webcam compositor');
			}

			// Hidden video elements to draw from
			screenVideoEl = document.createElement('video');
			screenVideoEl.srcObject = screenStream;
			screenVideoEl.muted = true;
			await screenVideoEl.play();
			// Wait for the first frame to decode — without this, the compositor
			// draws black frames until the video element produces decoded output
			await new Promise<void>((resolve) => {
				if (screenVideoEl!.videoWidth > 0) { resolve(); return; }
				screenVideoEl!.addEventListener('loadeddata', () => resolve(), { once: true });
			});
			if (regionRect) {
				// Region mode: canvas matches the cropped region size
				compositorCanvas.width = regionRect.width;
				compositorCanvas.height = regionRect.height;
				logger.info('record', `Region compositor: ${regionRect.width}x${regionRect.height}`);
			} else {
				compositorCanvas.width = screenVideoEl.videoWidth || canvasW;
				compositorCanvas.height = screenVideoEl.videoHeight || canvasH;

				// Cap compositor at 4K to keep browser canvas encoding responsive while preserving Retina/ultrawide detail
				const MAX_COMPOSITOR_WIDTH = 3840;
				const MAX_COMPOSITOR_HEIGHT = 2160;
				const scale = Math.min(MAX_COMPOSITOR_WIDTH / compositorCanvas.width, MAX_COMPOSITOR_HEIGHT / compositorCanvas.height, 1);
				if (scale < 1) {
					compositorCanvas.width = Math.round(compositorCanvas.width * scale);
					compositorCanvas.height = Math.round(compositorCanvas.height * scale);
					logger.info('record', `Compositor downscaled to ${compositorCanvas.width}x${compositorCanvas.height}`);
				}
			}

			if (appState.webcamStream) {
				webcamVideoEl = document.createElement('video');
				webcamVideoEl.srcObject = appState.webcamStream;
				webcamVideoEl.muted = true;
				await webcamVideoEl.play();
			}

			// Share the decoded video element with WebcamBubble to avoid dual decode
			if (webcamVideoEl) appState.webcamVideoEl = webcamVideoEl;

			// Draw the first frame synchronously so captureStream doesn't
			// start with a black canvas (rAF hasn't fired yet)
			const w = compositorCanvas.width;
			const h = compositorCanvas.height;
			if (regionRect) {
				compositorCtx.drawImage(screenVideoEl, regionRect.x, regionRect.y, regionRect.width, regionRect.height, 0, 0, w, h);
			} else {
				compositorCtx.drawImage(screenVideoEl, 0, 0, w, h);
			}

			startCompositorLoop();

			if (!('captureStream' in compositorCanvas)) {
				logger.warn('record', 'captureStream not available — recording without webcam overlay');
				videoTracks = screenStream.getVideoTracks();
			} else {
				const canvasStream = compositorCanvas.captureStream(30);
				videoTracks = canvasStream.getVideoTracks();
				logger.info('record', `Compositor: ${compositorCanvas.width}x${compositorCanvas.height}${webcamVideoEl ? ' with webcam overlay' : ''}`);
			}
		} else {
			if (!screenStream) throw new Error('Screen capture was lost');
			videoTracks = screenStream.getVideoTracks();
		}

		if (!screenStream || !audioStream) throw new Error('Media streams were lost');

		// Combine video + mic audio into one stream
		const combinedStream = new MediaStream([
			...videoTracks,
			...audioStream.getAudioTracks()
		]);

		// Determine supported MIME type
		const mimeType = selectVideoMimeType();

		mediaRecorder = new MediaRecorder(combinedStream, {
			...(mimeType ? { mimeType } : {}),
			videoBitsPerSecond: 12_000_000
		});

		mediaRecorder.ondataavailable = async (event) => {
			if (event.data.size > 0) {
				logger.recordingChunk(chunkIndex, event.data.size);
				if (isTauri()) {
					const buffer = await event.data.arrayBuffer();
					const bytes = new Uint8Array(buffer);
					await tauriInvoke('save_recording_chunk', {
						sessionId,
						chunk: bytes,
						chunkIndex: chunkIndex++
					});
				} else {
					recordedChunks.push(event.data);
					chunkIndex++;
				}
			}
		};

		// Capture in 5-second chunks for progressive saving (reduces IPC overhead vs 1s)
		mediaRecorder.start(5000);

		// Record audio separately (clean audio-only track for ElevenLabs S2S)
		if (!isTauri()) {
			const audioOnlyStream = new MediaStream([...audioStream!.getAudioTracks()]);
			const audioMime = MediaRecorder.isTypeSupported('audio/webm;codecs=opus')
				? 'audio/webm;codecs=opus'
				: '';
			audioRecorder = new MediaRecorder(audioOnlyStream, {
				...(audioMime ? { mimeType: audioMime } : {})
			});
			audioRecorder.ondataavailable = (event) => {
				if (event.data.size > 0) audioChunks.push(event.data);
			};
			audioRecorder.start(5000);
			logger.info('record', 'Audio-only recorder started for S2S');
		}

		return true;
	} catch (err) {
		if (tauriWindow) {
			try {
				await tauriWindow.unminimize();
				await tauriWindow.setFocus();
			} catch { /* best effort */ }
		}
		cleanup();
		throw err;
	}
}

/* v8 ignore stop */

/** Webcam bubble dimensions — 12% of canvas width, clamped to 100-240px for visibility at all resolutions */
export function computeWebcamBubbleRect(
	canvasW: number,
	canvasH: number,
	position: 'bottom-left' | 'bottom-right'
): { x: number; y: number; diameter: number; centerX: number; centerY: number; radius: number } {
	const diameter = Math.max(100, Math.min(240, canvasW * 0.12));
	const margin = Math.max(16, canvasW * 0.02);
	const x = position === 'bottom-right' ? canvasW - diameter - margin : margin;
	const y = canvasH - diameter - margin;
	return { x, y, diameter, centerX: x + diameter / 2, centerY: y + diameter / 2, radius: diameter / 2 };
}

function startCompositorLoop() {
	let lastFrameTime = 0;
	const FRAME_INTERVAL = 1000 / 30;

	function drawFrame(timestamp: number) {
		if (!compositorCtx || !compositorCanvas || !screenVideoEl) return;

		if (timestamp - lastFrameTime < FRAME_INTERVAL) {
			compositorFrameId = requestAnimationFrame(drawFrame);
			return;
		}
		lastFrameTime = timestamp;

		try {
			const w = compositorCanvas.width;
			const h = compositorCanvas.height;

			// Draw screen capture (cropped to region if active)
			if (regionRect) {
				compositorCtx.drawImage(screenVideoEl, regionRect.x, regionRect.y, regionRect.width, regionRect.height, 0, 0, w, h);
			} else {
				compositorCtx.drawImage(screenVideoEl, 0, 0, w, h);
			}

			// Draw circular webcam overlay
			if (webcamVideoEl && appState.webcamStream) {
				const position = appState.config.preferences.webcam_position ?? 'bottom-right';
				const { x, y, diameter, centerX, centerY, radius } = computeWebcamBubbleRect(w, h, position);

				// Crop webcam to center square for cover-fit
				const vw = webcamVideoEl.videoWidth || 640;
				const vh = webcamVideoEl.videoHeight || 480;
				const srcSize = Math.min(vw, vh);
				const sx = (vw - srcSize) / 2;
				const sy = (vh - srcSize) / 2;

				// Mirror webcam horizontally (selfie-cam effect) so user movements appear natural
				compositorCtx.save();
				compositorCtx.beginPath();
				compositorCtx.arc(centerX, centerY, radius, 0, Math.PI * 2);
				compositorCtx.clip();
				compositorCtx.translate(centerX, 0);
				compositorCtx.scale(-1, 1);
				compositorCtx.translate(-centerX, 0);
				compositorCtx.drawImage(webcamVideoEl, sx, sy, srcSize, srcSize, x, y, diameter, diameter);
				compositorCtx.restore();

				// Border ring
				compositorCtx.beginPath();
				compositorCtx.arc(centerX, centerY, radius, 0, Math.PI * 2);
				compositorCtx.strokeStyle = 'rgba(51, 65, 85, 0.8)';
				compositorCtx.lineWidth = 3;
				compositorCtx.stroke();
			}
		} catch (err) {
			logger.warn('record', 'Compositor frame draw failed', err);
		}

		compositorFrameId = requestAnimationFrame(drawFrame);
	}

	compositorFrameId = requestAnimationFrame(drawFrame);
}

/* v8 ignore start -- WebRTC webcam requires browser runtime */
async function getWebcamStream(): Promise<MediaStream | null> {
	try {
		return await navigator.mediaDevices.getUserMedia({
			video: { width: { ideal: 640 }, height: { ideal: 480 }, frameRate: { ideal: 24 } },
			audio: false
		});
	} catch (err) {
		const msg = err instanceof DOMException
			? `Webcam unavailable: ${err.message}`
			: 'Webcam unavailable';
		logger.warn('webcam', msg);
		if (!usingNativeRecorder) {
			appState.errorMessage = msg + '. Recording without webcam.';
		}
		return null;
	}
}

/* v8 ignore stop */

export function pauseRecording() {
	if (usingNativeRecorder) {
		enqueueNativeControl('pause', 'native_pause_recording');
		return;
	}
	if (mediaRecorder?.state === 'recording') {
		mediaRecorder.pause();
		audioRecorder?.pause();
		if (compositorFrameId) {
			cancelAnimationFrame(compositorFrameId);
			compositorFrameId = 0;
		}
	}
}

export function resumeRecording() {
	if (usingNativeRecorder) {
		enqueueNativeControl('resume', 'native_resume_recording');
		return;
	}
	if (mediaRecorder?.state === 'paused') {
		mediaRecorder.resume();
		audioRecorder?.resume();
		if (compositorCanvas && !compositorFrameId) {
			startCompositorLoop();
		}
	}
}

/* v8 ignore start -- Native & WebRTC stop/cleanup require desktop/browser runtime */
export async function stopRecording(): Promise<string> {
	if (usingNativeRecorder) {
		try {
			await nativeControlQueue;
			const path = await tauriInvoke<string>('native_stop_recording');
			logger.info('record', `Native recording finalized: ${path}`);
			cleanup();
			return path;
		} catch (e) {
			cleanup();
			throw e;
		}
	}

	return new Promise((resolve, reject) => {
		if (!mediaRecorder) {
			reject(new Error('No active recording'));
			return;
		}

		// Stop audio recorder first
		if (audioRecorder?.state !== 'inactive') {
			audioRecorder?.stop();
		}

		mediaRecorder.onstop = async () => {
			try {
				if (isTauri()) {
					const path = await tauriInvoke<string>('finalize_recording', { sessionId });
					logger.recordingStop(chunkIndex);
					logger.info('record', `Finalized: ${path}`);
					cleanup();
					resolve(path);
				} else {
					const videoBlob = new Blob(recordedChunks, { type: 'video/webm' });
					const audioBlobOnly = new Blob(audioChunks, { type: 'audio/webm' });
					const url = URL.createObjectURL(videoBlob);
					logger.recordingStop(chunkIndex);
					logger.info('record', `Video: ${(videoBlob.size / 1024 / 1024).toFixed(1)}MB`);
					logger.info('record', `Audio: ${(audioBlobOnly.size / 1024).toFixed(0)}KB`);
					blobStore.setVideo(videoBlob);
					blobStore.setAudio(audioBlobOnly);
					recordedChunks = [];
					audioChunks = [];
					cleanup();
					resolve(url);
				}
			} catch (e) {
				cleanup();
				reject(e);
			}
		};

		mediaRecorder.stop();
	});
}

export function cancelRecording() {
	recordingGeneration += 1;
	lastCancelledGeneration = recordingGeneration;
	if (usingNativeRecorder) {
		tauriInvoke('native_cancel_picker').catch(() => {});
		tauriInvoke('native_cancel_recording').catch(() => {});
	}
	recordedChunks = [];
	audioChunks = [];
	if (audioRecorder?.state !== 'inactive') audioRecorder?.stop();
	cleanup();
}

function cleanup() {
	if (nativeStoppedUnlisten) {
		nativeStoppedUnlisten();
		nativeStoppedUnlisten = null;
	}
	usingNativeRecorder = false;

	if (compositorFrameId) {
		cancelAnimationFrame(compositorFrameId);
		compositorFrameId = 0;
	}
	if (screenVideoEl) {
		screenVideoEl.pause();
		screenVideoEl.srcObject = null;
	}
	if (webcamVideoEl) {
		webcamVideoEl.pause();
		webcamVideoEl.srcObject = null;
	}
	screenVideoEl = null;
	webcamVideoEl = null;
	appState.webcamVideoEl = null;
	compositorCanvas = null;
	compositorCtx = null;
	// Stop all media tracks individually — screen, audio, and webcam are separate streams with independent lifecycles
	screenStream?.getTracks().forEach((t) => t.stop());
	audioStream?.getTracks().forEach((t) => t.stop());
	appState.webcamStream?.getTracks().forEach((t) => t.stop());
	screenStream = null;
	audioStream = null;
	appState.webcamStream = null;
	mediaRecorder = null;
	audioRecorder = null;
	// Resolve any pending region selection before nullifying to prevent dangling promises
	if (regionResolve) regionResolve(null);
	regionRect = null;
	regionResolve = null;
	appState.regionScreenshot = '';
	appState.regionSourceWidth = 0;
	appState.regionSourceHeight = 0;
}

/* v8 ignore stop */

export async function getAudioDevices(): Promise<MediaDeviceInfo[]> {
	if (await isNativeCaptureSupported()) {
		try {
			const nativeDevices = await tauriInvoke<NativeAudioInput[]>('list_audio_inputs');
			// Put the macOS system default microphone first so it is preselected
			const sorted = [...nativeDevices].sort((a, b) => Number(b.isDefault) - Number(a.isDefault));
			return sorted.map((d) => ({
				deviceId: d.id,
				groupId: '',
				kind: 'audioinput' as MediaDeviceKind,
				label: d.label,
				toJSON() {
					return this;
				}
			}));
		} catch (err) {
			// Do not fall back to browser MediaDeviceInfo IDs in native mode — AVFoundation
			// cannot resolve browser hash IDs, so keep selection on System Default instead.
			logger.warn('audio', 'Failed to list native audio inputs; using System Default', err);
			return [];
		}
	}
	const devices = await navigator.mediaDevices.enumerateDevices();
	return devices.filter((d) => d.kind === 'audioinput');
}

/** Map a CSS-space selection rectangle to source video pixel coordinates */
export function mapSelectionToSource(
	sel: RegionRect,
	displayW: number,
	displayH: number,
	sourceW: number,
	sourceH: number
): RegionRect {
	if (displayW === 0 || displayH === 0) {
		return { x: 0, y: 0, width: 0, height: 0 };
	}
	const scaleX = sourceW / displayW;
	const scaleY = sourceH / displayH;
	return {
		x: Math.round(sel.x * scaleX),
		y: Math.round(sel.y * scaleY),
		width: Math.round(sel.width * scaleX),
		height: Math.round(sel.height * scaleY)
	};
}

/** Called by RegionSelector when user finishes drawing a selection rectangle */
export function confirmRegionSelection(rect: RegionRect): void {
	if (regionResolve) {
		regionResolve(rect);
	}
}

/** Called by RegionSelector when user cancels (Escape key) — resolves with null to exit cleanly */
export function cancelRegionSelection(): void {
	if (regionResolve) {
		regionResolve(null);
	}
}
