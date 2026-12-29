import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
	generateSessionId,
	selectVideoMimeType,
	recordingMimeTypeFromPath,
	computeContainedImageRect,
	syncNativeWebcamPosition,
	getAudioDevices,
	pauseRecording,
	cancelRecording,
	computeWebcamBubbleRect,
	captureModeToDisplaySurface,
	confirmRegionSelection,
	cancelRegionSelection,
	mapSelectionToSource
} from './recorder.svelte';
import { blobStore } from './blobStore';

describe('generateSessionId', () => {
	it('starts with "rec-" prefix', () => {
		const id = generateSessionId();
		expect(id.startsWith('rec-')).toBe(true);
	});

	it('contains timestamp component between first and second hyphen', () => {
		const id = generateSessionId();
		const parts = id.split('-');
		// parts[0] = "rec", parts[1] = timestamp (Date.now()), parts[2] = random
		const timestamp = Number(parts[1]);
		expect(timestamp).toBeGreaterThan(0);
		// Timestamp should be a recent Date.now() value
		expect(timestamp).toBeLessThanOrEqual(Date.now());
		expect(timestamp).toBeGreaterThan(Date.now() - 10000);
	});

	it('contains random suffix', () => {
		const id = generateSessionId();
		const parts = id.split('-');
		// The random suffix is the last part
		const suffix = parts[2];
		expect(suffix.length).toBeGreaterThan(0);
		// Should be alphanumeric (base-36)
		expect(suffix).toMatch(/^[a-z0-9]+$/);
	});

	it('generates 100 unique IDs', () => {
		const ids = new Set<string>();
		for (let i = 0; i < 100; i++) {
			ids.add(generateSessionId());
		}
		expect(ids.size).toBe(100);
	});
});

describe('selectVideoMimeType', () => {
	const originalMediaRecorder = globalThis.MediaRecorder;

	afterEach(() => {
		if (originalMediaRecorder) {
			globalThis.MediaRecorder = originalMediaRecorder;
		} else {
			delete (globalThis as any).MediaRecorder;
		}
	});

	it('prefers vp9,opus when supported', () => {
		(globalThis as any).MediaRecorder = {
			isTypeSupported: () => true
		};
		expect(selectVideoMimeType()).toBe('video/webm;codecs=vp9,opus');
	});

	it('falls back to h264,opus then vp8,opus', () => {
		(globalThis as any).MediaRecorder = {
			isTypeSupported: (type: string) => type === 'video/webm;codecs=h264,opus'
		};
		expect(selectVideoMimeType()).toBe('video/webm;codecs=h264,opus');

		(globalThis as any).MediaRecorder = {
			isTypeSupported: (type: string) => type === 'video/webm;codecs=vp8,opus'
		};
		expect(selectVideoMimeType()).toBe('video/webm;codecs=vp8,opus');
	});

	it('falls back to video/webm when codec strings are unsupported', () => {
		(globalThis as any).MediaRecorder = {
			isTypeSupported: (type: string) => type === 'video/webm'
		};
		expect(selectVideoMimeType()).toBe('video/webm');
	});

	it('returns empty when no webm support', () => {
		(globalThis as any).MediaRecorder = {
			isTypeSupported: () => false
		};
		expect(selectVideoMimeType()).toBe('');
	});
});

describe('recordingMimeTypeFromPath', () => {
	it('returns video/mp4 for native mp4 recordings', () => {
		expect(recordingMimeTypeFromPath('/tmp/voiceover-recordings/rec-1.mp4')).toBe('video/mp4');
		expect(recordingMimeTypeFromPath('/tmp/voiceover-recordings/rec-1.MP4')).toBe('video/mp4');
	});

	it('returns video/webm for legacy webm recordings', () => {
		expect(recordingMimeTypeFromPath('/tmp/voiceover-recordings/rec-1.webm')).toBe('video/webm');
	});
});

describe('computeContainedImageRect', () => {
	it('letterboxes an ultrawide 32:9 display vertically inside a 900x640 window without stretching', () => {
		const rect = computeContainedImageRect(900, 640, 6720, 1890);
		expect(rect.x).toBe(0);
		expect(rect.width).toBe(900);
		expect(rect.height).toBeCloseTo(900 * (1890 / 6720), 4);
		expect(rect.y).toBeCloseTo((640 - rect.height) / 2, 4);
		expect(rect.width / rect.height).toBeCloseTo(6720 / 1890, 4);
	});

	it('pillarboxes a tall image horizontally inside a wide container', () => {
		const rect = computeContainedImageRect(1000, 500, 1000, 1000);
		expect(rect.y).toBe(0);
		expect(rect.height).toBe(500);
		expect(rect.width).toBe(500);
		expect(rect.x).toBe(250);
	});

	it('returns zero rect for non-positive dimensions', () => {
		expect(computeContainedImageRect(0, 640, 1920, 1080)).toEqual({ x: 0, y: 0, width: 0, height: 0 });
		expect(computeContainedImageRect(900, 640, 0, 1080)).toEqual({ x: 0, y: 0, width: 0, height: 0 });
	});
});

describe('getAudioDevices', () => {
	it('filters to only audioinput devices', async () => {
		const mockDevices = [
			{ kind: 'audioinput', deviceId: 'mic1', label: 'Mic 1' },
			{ kind: 'videoinput', deviceId: 'cam1', label: 'Camera 1' },
			{ kind: 'audiooutput', deviceId: 'spk1', label: 'Speaker 1' },
			{ kind: 'audioinput', deviceId: 'mic2', label: 'Mic 2' }
		];

		vi.stubGlobal('navigator', {
			mediaDevices: {
				enumerateDevices: vi.fn().mockResolvedValue(mockDevices)
			}
		});

		const devices = await getAudioDevices();
		expect(devices).toHaveLength(2);
		expect(devices.every((d) => d.kind === 'audioinput')).toBe(true);
		expect(devices[0].deviceId).toBe('mic1');
		expect(devices[1].deviceId).toBe('mic2');

		vi.unstubAllGlobals();
	});
});

describe('captureModeToDisplaySurface', () => {
	it('maps fullscreen to monitor', () => {
		expect(captureModeToDisplaySurface('fullscreen')).toBe('monitor');
	});

	it('maps window to window', () => {
		expect(captureModeToDisplaySurface('window')).toBe('window');
	});

	it('maps region to monitor (captures full screen before cropping)', () => {
		expect(captureModeToDisplaySurface('region')).toBe('monitor');
	});
});

describe('mapSelectionToSource', () => {
	it('scales 2x for Retina displays', () => {
		const result = mapSelectionToSource(
			{ x: 100, y: 50, width: 400, height: 300 },
			960, 540, 1920, 1080
		);
		expect(result).toEqual({ x: 200, y: 100, width: 800, height: 600 });
	});

	it('returns identity at 1:1 scaling', () => {
		const result = mapSelectionToSource(
			{ x: 10, y: 20, width: 300, height: 200 },
			1920, 1080, 1920, 1080
		);
		expect(result).toEqual({ x: 10, y: 20, width: 300, height: 200 });
	});

	it('handles non-uniform scaling', () => {
		const result = mapSelectionToSource(
			{ x: 100, y: 100, width: 200, height: 200 },
			800, 400, 1600, 1200
		);
		// scaleX = 2, scaleY = 3
		expect(result).toEqual({ x: 200, y: 300, width: 400, height: 600 });
	});

	it('rounds fractional results', () => {
		const result = mapSelectionToSource(
			{ x: 33, y: 33, width: 100, height: 100 },
			1000, 1000, 1920, 1080
		);
		expect(result).toEqual({ x: 63, y: 36, width: 192, height: 108 });
	});

	it('returns zero rect when display dimensions are zero', () => {
		const result = mapSelectionToSource(
			{ x: 100, y: 100, width: 200, height: 200 },
			0, 0, 1920, 1080
		);
		expect(result).toEqual({ x: 0, y: 0, width: 0, height: 0 });
	});
});

describe('guard functions', () => {
	it('pauseRecording does not throw with no active recorder', () => {
		expect(() => pauseRecording()).not.toThrow();
	});

	it('cancelRecording does not throw with no active recording', () => {
		expect(() => cancelRecording()).not.toThrow();
	});

	it('confirmRegionSelection does not throw with no pending selection', () => {
		expect(() => confirmRegionSelection({ x: 0, y: 0, width: 100, height: 100 })).not.toThrow();
	});

	it('cancelRegionSelection does not throw with no pending selection', () => {
		expect(() => cancelRegionSelection()).not.toThrow();
	});

	it('syncNativeWebcamPosition does not throw when idle', () => {
		expect(() => syncNativeWebcamPosition('bottom-left')).not.toThrow();
	});
});

describe('computeWebcamBubbleRect', () => {
	it('clamps minimum diameter at 100', () => {
		const r = computeWebcamBubbleRect(500, 400, 'bottom-right');
		expect(r.diameter).toBe(100);
	});

	it('scales diameter to 12% of canvas width', () => {
		const r = computeWebcamBubbleRect(1500, 1000, 'bottom-right');
		expect(r.diameter).toBe(180);
	});

	it('clamps maximum diameter at 240', () => {
		const r = computeWebcamBubbleRect(4000, 2000, 'bottom-right');
		expect(r.diameter).toBe(240);
	});

	it('positions bottom-right within canvas bounds', () => {
		const r = computeWebcamBubbleRect(1920, 1080, 'bottom-right');
		expect(r.x + r.diameter).toBeLessThanOrEqual(1920);
		expect(r.y + r.diameter).toBeLessThanOrEqual(1080);
		expect(r.x).toBeGreaterThan(1920 / 2); // right side
	});

	it('positions bottom-left near left edge', () => {
		const r = computeWebcamBubbleRect(1920, 1080, 'bottom-left');
		expect(r.x).toBeLessThan(100);
		expect(r.x).toBeGreaterThanOrEqual(16);
	});

	it('computes correct center coordinates', () => {
		const r = computeWebcamBubbleRect(1920, 1080, 'bottom-right');
		expect(r.centerX).toBe(r.x + r.diameter / 2);
		expect(r.centerY).toBe(r.y + r.diameter / 2);
		expect(r.radius).toBe(r.diameter / 2);
	});

	it('handles zero-width canvas deterministically', () => {
		const r = computeWebcamBubbleRect(0, 0, 'bottom-right');
		expect(r.diameter).toBe(100); // min clamp
	});
});

describe('blobStore', () => {
	afterEach(() => blobStore.clear());

	it('stores and retrieves video blob', () => {
		const blob = new Blob(['test'], { type: 'video/webm' });
		blobStore.setVideo(blob);
		expect(blobStore.getVideo()).toBe(blob);
	});

	it('stores and retrieves audio blob', () => {
		const blob = new Blob(['test'], { type: 'audio/webm' });
		blobStore.setAudio(blob);
		expect(blobStore.getAudio()).toBe(blob);
	});

	it('clears both blobs', () => {
		blobStore.setVideo(new Blob(['v']));
		blobStore.setAudio(new Blob(['a']));
		blobStore.clear();
		expect(blobStore.getVideo()).toBeNull();
		expect(blobStore.getAudio()).toBeNull();
	});

	it('returns null when no blob set', () => {
		expect(blobStore.getVideo()).toBeNull();
		expect(blobStore.getAudio()).toBeNull();
	});
});
