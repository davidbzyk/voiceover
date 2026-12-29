<script lang="ts">
	import { goto } from '$app/navigation';
	import { appState, isTauri } from '$lib/state.svelte';
	import { recordingMimeTypeFromPath } from '$lib/recorder.svelte';
	import { logger } from '$lib/logger';
	import { blobStore } from '$lib/blobStore';
	import { refreshDriveToken, driveUploadWithToken, DriveUploadError } from '$lib/drive';

	import { onDestroy, onMount } from 'svelte';
	import VoicePicker from '$lib/VoicePicker.svelte';
	import { activeConversion, runExclusive } from '$lib/activeConversion.svelte';
	import {
		cancelConversion,
		choiceReady,
		releaseObjectUrl,
		fileObjectUrl,
		runConversion,
		type VoiceChoice
	} from '$lib/conversion';
	import { describeChoice, localVoices } from '$lib/localVoice.svelte';

	let isProcessing = $state(false);
	let processingError = $state('');
	let videoSrc = $state('');
	let voiceChoice = $state<VoiceChoice | null>(null);
	/** Voice the saved file currently has; null for an unconverted recording. */
	let savedVoice = $state<VoiceChoice | null>(null);
	/** True while a conversion this page is not showing runs (a Library card's, or one started before a revisit). */
	const busyElsewhere = $derived(!!activeConversion.owner && !isProcessing);

	/** Set once the page closes; a conversion that outlives it must not hand it a new video. */
	let destroyed = false;

	/** Swap the player to another video, releasing the old object URL. */
	function showVideo(url: string) {
		if (destroyed) {
			releaseObjectUrl(url, appState.recordingPath);
			return;
		}
		releaseObjectUrl(videoSrc, appState.recordingPath);
		videoSrc = url;
	}

	onDestroy(() => {
		destroyed = true;
		releaseObjectUrl(videoSrc, appState.recordingPath);
	});

	/** Load the saved mp4 into the player so the new voice can be heard. */
	async function showSavedOutput() {
		try {
			showVideo(await fileObjectUrl(appState.outputPath, 'video/mp4'));
		} catch (e) {
			logger.error('preview', 'Failed to load saved video', e);
		}
	}

	onMount(async () => {
		if (!appState.recordingPath) return;
		if (appState.recordingPath.startsWith('blob:')) {
			videoSrc = appState.recordingPath;
		} else if (isTauri()) {
			// Read the file into a blob URL (asset protocol is unreliable in WKWebView)
			try {
				showVideo(
					await fileObjectUrl(
						appState.recordingPath,
						recordingMimeTypeFromPath(appState.recordingPath)
					)
				);
			} catch (e) {
				logger.error('preview', 'Failed to load video preview', e);
			}
		}
	});

	async function processAndSave() {
		isProcessing = true;
		processingError = '';
		appState.processingProgress = 0;
		appState.processingStage = 'Starting...';
		logger.pipelineStart(appState.config.preferences.voice_replacement_enabled);

		try {
			if (isTauri()) {
				await processViaTauri();
			} else {
				await processViaBrowser();
			}
		} catch (err) {
			const msg = err instanceof Error ? err.message : String(err);
			processingError = msg;
			logger.pipelineError(msg);
		}
		isProcessing = false;
	}

	function onProgress(stage: string, percent: number) {
		appState.processingProgress = percent;
		appState.processingStage = stage;
		logger.pipelineStage(stage, percent);
	}

	async function processViaTauri() {
		const replace = appState.config.preferences.voice_replacement_enabled;
		// A plain save has nothing to stop, so only a voice conversion offers Cancel.
		const result = await runExclusive(
			'preview',
			() =>
				runConversion(
					'process_recording',
					{ recordingPath: appState.recordingPath, voiceReplacement: replace, voiceChoice },
					onProgress
				),
			replace
		);
		appState.outputPath = result;
		appState.recordingState = 'saved';
		appState.libraryStale = true;
		savedVoice = replace ? voiceChoice : null;
		logger.pipelineComplete(result);
		await showSavedOutput();
	}

	/** Convert the saved recording again, from its original voice, into the picked voice. */
	async function convertAgain() {
		isProcessing = true;
		processingError = '';
		appState.processingProgress = 0;
		appState.processingStage = 'Starting...';
		try {
			await runExclusive('preview', () =>
				runConversion('reconvert_recording', { path: appState.outputPath, voiceChoice }, onProgress)
			);
			savedVoice = voiceChoice;
			appState.libraryStale = true;
			await showSavedOutput();
		} catch (err) {
			processingError = err instanceof Error ? err.message : String(err);
			logger.pipelineError(processingError);
		}
		isProcessing = false;
	}

	async function processViaBrowser() {
		const blob = blobStore.getVideo();
		if (!blob) {
			throw new Error('No recording data found');
		}

		if (!appState.config.preferences.voice_replacement_enabled) {
			// No voice replacement — just download the raw recording
			appState.processingStage = 'Preparing download...';
			appState.processingProgress = 100;
			downloadBlob(blob, `voiceover-${Date.now()}.webm`);
			appState.outputPath = 'Downloaded';
			appState.recordingState = 'saved';
			logger.pipelineComplete('browser download (raw)');
			return;
		}

		// Voice replacement in browser mode
		const apiKey = appState.config.elevenlabs_api_key.trim();
		const voice = appState.selectedVoice;
		if (!apiKey) throw new Error('ElevenLabs API key not set — go to Settings');
		if (!voice) throw new Error('No voice selected — go to Settings');

		// Step 1: Get the separate audio-only recording
		appState.processingStage = 'Preparing audio...';
		appState.processingProgress = 10;
		logger.pipelineStage('Preparing audio', 10);

		// Use the audio-only blob recorded separately (clean, no video data)
		let audioBlob = blobStore.getAudio();
		if (!audioBlob || audioBlob.size === 0) {
			logger.warn('pipeline', 'No separate audio blob, extracting from video');
			audioBlob = await extractAudioFromBlob(blob);
		}
		logger.info('pipeline', `Audio for S2S: ${(audioBlob.size / 1024).toFixed(0)}KB, type=${audioBlob.type}`);

		// Step 2: Send to ElevenLabs S2S
		appState.processingStage = 'Transforming voice...';
		appState.processingProgress = 20;
		logger.elevenLabsS2S(voice.id);

		const s2sStart = performance.now();
		const formData = new FormData();
		formData.append('audio', audioBlob, 'input.webm');
		formData.append('model_id', 'eleven_multilingual_sts_v2');
		formData.append('remove_background_noise', 'true');

		const s2sResp = await fetch(
			`https://api.elevenlabs.io/v1/speech-to-speech/${voice.id}?output_format=mp3_44100_128`,
			{
				method: 'POST',
				headers: { 'xi-api-key': apiKey },
				body: formData
			}
		);

		if (!s2sResp.ok) {
			const body = await s2sResp.text();
			throw new Error(`ElevenLabs S2S error ${s2sResp.status}: ${body}`);
		}

		const transformedBlob = await s2sResp.blob();
		logger.elevenLabsS2SDone(performance.now() - s2sStart);
		logger.info('pipeline', `Transformed audio: ${(transformedBlob.size / 1024).toFixed(0)}KB`);

		// Step 3: Splice video + new audio using ffmpeg.wasm
		appState.processingStage = 'Loading ffmpeg...';
		appState.processingProgress = 70;
		logger.pipelineStage('Loading ffmpeg.wasm', 70);

		const { FFmpeg } = await import('@ffmpeg/ffmpeg');
		const { fetchFile, toBlobURL } = await import('@ffmpeg/util');

		const ffmpegInstance = new FFmpeg();
		ffmpegInstance.on('log', ({ message }) => {
			logger.debug('ffmpeg', message);
		});
		ffmpegInstance.on('progress', ({ progress }) => {
			const pct = 75 + progress * 20;
			appState.processingProgress = pct;
		});

		// Load single-threaded ESM core
		// Use direct URL — Vite serves static/ at root, same origin = importable
		logger.info('ffmpeg', 'Loading core from /ffmpeg/...');
		try {
			await ffmpegInstance.load({
				coreURL: new URL('/ffmpeg/ffmpeg-core.js', window.location.origin).href,
				wasmURL: new URL('/ffmpeg/ffmpeg-core.wasm', window.location.origin).href
			});
		} catch (loadErr) {
			logger.warn('ffmpeg', `Direct load failed: ${loadErr}, trying toBlobURL fallback...`);
			const coreURL = await toBlobURL('/ffmpeg/ffmpeg-core.js', 'text/javascript');
			const wasmURL = await toBlobURL('/ffmpeg/ffmpeg-core.wasm', 'application/wasm');
			await ffmpegInstance.load({ coreURL, wasmURL });
		}

		logger.pipelineStage('Splicing video + audio', 75);
		appState.processingStage = 'Splicing video + audio...';

		await ffmpegInstance.writeFile('video.webm', await fetchFile(blob));
		await ffmpegInstance.writeFile('voice.mp3', await fetchFile(transformedBlob));

		// Mute first 0.5s of transformed audio (removes S2S startup squelch)
		// volume=0 for 0-0.5s, then fade in over 0.1s — keeps perfect sync
		await ffmpegInstance.exec([
			'-i', 'video.webm',
			'-i', 'voice.mp3',
			'-map', '0:v:0',
			'-map', '1:a:0',
			'-c:v', 'copy',
			'-af', 'volume=enable=\'between(t,0,0.5)\':volume=0,afade=t=in:st=0.5:d=0.1',
			'-c:a', 'libopus',
			'-b:a', '128k',
			'-shortest',
			'output.webm'
		]);

		const outputData = await ffmpegInstance.readFile('output.webm');
		const outputBlob = new Blob([outputData as BlobPart], { type: 'video/webm' });
		ffmpegInstance.terminate();

		appState.processingStage = 'Complete!';
		appState.processingProgress = 100;

		const filename = `voiceover-${Date.now()}.webm`;
		downloadBlob(outputBlob, filename);

		blobStore.setVideo(outputBlob);
		appState.outputPath = `Downloaded: ${filename}`;
		appState.recordingState = 'saved';
		logger.pipelineComplete(`browser: ${filename} (${(outputBlob.size / 1024 / 1024).toFixed(1)}MB)`);
	}

	async function extractAudioFromBlob(videoBlob: Blob): Promise<Blob> {
		const arrayBuffer = await videoBlob.arrayBuffer();
		const audioCtx = new AudioContext();

		try {
			const audioBuffer = await audioCtx.decodeAudioData(arrayBuffer);
			await audioCtx.close();

			logger.info('pipeline', `Decoded audio: ${audioBuffer.duration.toFixed(1)}s, ${audioBuffer.sampleRate}Hz, ${audioBuffer.numberOfChannels}ch`);

			if (audioBuffer.duration > 300) {
				throw new Error(`Recording is ${Math.floor(audioBuffer.duration / 60)}m ${Math.floor(audioBuffer.duration % 60)}s — ElevenLabs S2S limit is 5 minutes. Record a shorter clip.`);
			}

			// Resample to 16kHz mono using OfflineAudioContext
			const targetRate = 16000;
			const targetLength = Math.ceil(audioBuffer.duration * targetRate);
			const offlineCtx = new OfflineAudioContext(1, targetLength, targetRate);
			const source = offlineCtx.createBufferSource();
			source.buffer = audioBuffer;
			source.connect(offlineCtx.destination);
			source.start();
			const rendered = await offlineCtx.startRendering();

			// Encode as proper WAV
			const wavBlob = encodeWav(rendered.getChannelData(0), targetRate);
			logger.info('pipeline', `WAV encoded: ${(wavBlob.size / 1024).toFixed(0)}KB, ${targetRate}Hz mono`);
			return wavBlob;
		} catch (err) {
			await audioCtx.close().catch(() => {});
			// Re-throw if it's our duration error
			if (err instanceof Error && err.message.includes('limit is 5 minutes')) throw err;
			// Fallback: send WebM directly (ElevenLabs can decode it)
			logger.warn('pipeline', `AudioContext decode failed: ${err}, sending WebM directly`);
			return new Blob([arrayBuffer], { type: 'audio/webm' });
		}
	}

	function encodeWav(samples: Float32Array, sampleRate: number): Blob {
		const buffer = new ArrayBuffer(44 + samples.length * 2);
		const view = new DataView(buffer);

		// WAV header
		const writeStr = (offset: number, str: string) => {
			for (let i = 0; i < str.length; i++) view.setUint8(offset + i, str.charCodeAt(i));
		};
		writeStr(0, 'RIFF');
		view.setUint32(4, 36 + samples.length * 2, true);
		writeStr(8, 'WAVE');
		writeStr(12, 'fmt ');
		view.setUint32(16, 16, true); // chunk size
		view.setUint16(20, 1, true); // PCM
		view.setUint16(22, 1, true); // mono
		view.setUint32(24, sampleRate, true);
		view.setUint32(28, sampleRate * 2, true); // byte rate
		view.setUint16(32, 2, true); // block align
		view.setUint16(34, 16, true); // bits per sample
		writeStr(36, 'data');
		view.setUint32(40, samples.length * 2, true);

		// Convert float32 to int16
		let offset = 44;
		for (let i = 0; i < samples.length; i++) {
			const s = Math.max(-1, Math.min(1, samples[i]));
			view.setInt16(offset, s < 0 ? s * 0x8000 : s * 0x7fff, true);
			offset += 2;
		}

		return new Blob([buffer], { type: 'audio/wav' });
	}

	function downloadBlob(blob: Blob, filename: string) {
		const url = URL.createObjectURL(blob);
		const a = document.createElement('a');
		a.href = url;
		a.download = filename;
		a.click();
		setTimeout(() => URL.revokeObjectURL(url), 5000);
	}

	let isUploading = $state(false);
	let driveLink = $state('');

	async function uploadToDrive() {
		if (!appState.config.google_drive.connected) return;
		isUploading = true;
		logger.driveUploadStart(appState.outputPath || 'blob');

		try {
			// Refresh token if expired (applies to both Tauri and browser mode)
			let token = appState.config.google_drive.access_token;
			const now = Math.floor(Date.now() / 1000);
			if (!appState.config.google_drive.expires_at || now >= appState.config.google_drive.expires_at) {
				logger.info('drive', 'Token expired, refreshing...');
				token = await refreshDriveToken();
			}

			if (isTauri()) {
				const { invoke, Channel } = await import('@tauri-apps/api/core');
				type DriveEvent =
					| { event: 'progress'; data: { percent: number } }
					| { event: 'complete'; data: { url: string } }
					| { event: 'error'; data: { message: string } };

				const onEvent = new Channel<DriveEvent>();
				onEvent.onmessage = (msg) => {
					if (msg.event === 'complete') driveLink = msg.data.url;
				};

				driveLink = await invoke<string>('upload_to_drive', {
					accessToken: token,
					filePath: appState.outputPath,
					onEvent
				});
			} else {
				const blob = blobStore.getVideo();
				if (!blob) throw new Error('No recording blob for upload');

				try {
					driveLink = await driveUploadWithToken(blob, token);
				} catch (err) {
					if (err instanceof DriveUploadError && err.status === 401) {
						// Token expired — refresh and retry
						token = await refreshDriveToken();
						driveLink = await driveUploadWithToken(blob, token);
					} else {
						throw err;
					}
				}
			}
			if (driveLink) logger.driveUploadDone(driveLink);
		} catch (err) {
			const msg = String(err);
			processingError = msg;
			logger.driveError(msg);
		}
		isUploading = false;
	}

	function discard() {
		appState.reset();
		goto('/');
	}

	function newRecording() {
		appState.reset();
		goto('/');
	}
</script>

<div class="preview">
	<h2 class="page-title">
		{#if appState.recordingState === 'saved'}
			✅ Saved
		{:else}
			Preview
		{/if}
	</h2>

	<!-- Video preview -->
	{#if videoSrc}
		<div class="video-container">
			<video controls src={videoSrc} class="video-player">
				<track kind="captions" />
			</video>
		</div>
	{/if}

	<!-- Voice replacement toggle -->
	{#if appState.recordingState !== 'saved'}
		<div class="toggle-row">
			<div>
				<div class="toggle-label">🎙️ Replace Voice</div>
				<div class="toggle-hint">
					{#if !appState.config.preferences.voice_replacement_enabled}
						Save raw recording
					{:else if !isTauri()}
						Using: {appState.selectedVoice?.name ?? 'None'}
					{/if}
				</div>
				{#if appState.config.preferences.voice_replacement_enabled && isTauri()}
					<VoicePicker bind:value={voiceChoice} disabled={isProcessing} />
				{/if}
			</div>
			<button
				class="toggle"
				class:active={appState.config.preferences.voice_replacement_enabled}
				aria-label="Toggle voice replacement"
				onclick={() =>
					(appState.config.preferences.voice_replacement_enabled =
						!appState.config.preferences.voice_replacement_enabled)}
				disabled={isProcessing}
			>
				<div class="toggle-knob"></div>
			</button>
		</div>
	{/if}

	<!-- Processing progress -->
	<!-- Also shown for a run started before this page remounted, so its Cancel stays reachable. -->
	{#if isProcessing || activeConversion.owner === 'preview'}
		<div class="progress-section">
			<div class="progress-header">
				<span>{appState.processingStage}</span>
				<span>{Math.round(appState.processingProgress)}%</span>
			</div>
			<div class="progress-bar">
				<div class="progress-fill" style="width: {appState.processingProgress}%"></div>
			</div>
			{#if isTauri() && activeConversion.owner === 'preview' && activeConversion.cancellable}
				<button class="link-btn cancel" onclick={cancelConversion}>Cancel</button>
			{/if}
		</div>
	{/if}

	<!-- Error -->
	{#if processingError}
		<div class="error-box">
			<div>{processingError}</div>
			<button class="link-btn" onclick={() => (processingError = '')}>Dismiss</button>
		</div>
	{/if}

	<!-- Saved state -->
	{#if appState.recordingState === 'saved'}
		<div class="saved-info">
			<div class="saved-label">Saved to:</div>
			<div class="saved-path">{appState.outputPath}</div>
			{#if savedVoice}
				<div class="saved-label">Converted with:</div>
				<div class="saved-path">
					{describeChoice(savedVoice, appState.config, localVoices.profiles, localVoices.engines)}
				</div>
			{/if}
		</div>

		{#if isTauri()}
			<div class="toggle-row">
				<div>
					<div class="toggle-label">🎙️ {savedVoice ? 'Convert again' : 'Replace voice'}</div>
					<div class="toggle-hint">From your original voice; the saved file is updated</div>
				</div>
				<div class="convert-again">
					<VoicePicker bind:value={voiceChoice} disabled={isProcessing} />
					<button class="btn primary small" onclick={convertAgain} disabled={isProcessing || busyElsewhere || !choiceReady(voiceChoice)}>
						{isProcessing ? 'Converting...' : 'Convert'}
					</button>
				</div>
			</div>
		{/if}

		{#if driveLink}
			<div class="drive-link">
				<div class="saved-label">Drive link:</div>
				<button class="link" onclick={async () => {
					if (isTauri()) {
						const { invoke } = await import('@tauri-apps/api/core');
						await invoke('plugin:shell|open', { path: driveLink });
					} else {
						window.open(driveLink, '_blank');
					}
				}}>{driveLink}</button>
			</div>
		{:else if appState.config.google_drive.connected}
			<button class="btn secondary" onclick={uploadToDrive} disabled={isUploading}>
				{isUploading ? 'Uploading...' : '☁️ Upload to Google Drive'}
			</button>
		{/if}

		<button class="btn primary" onclick={newRecording}>🎬 New Recording</button>
	{:else}
		<!-- Action buttons -->
		<div class="actions">
			<button
				class="btn primary"
				onclick={processAndSave}
				disabled={isProcessing ||
					busyElsewhere ||
					(isTauri() && appState.config.preferences.voice_replacement_enabled && !choiceReady(voiceChoice))}
			>
				{isProcessing ? 'Processing...' : '💾 Save MP4'}
			</button>
			<button class="btn secondary" onclick={discard} disabled={isProcessing}>🗑️ Discard</button>
		</div>
	{/if}
</div>

<style>
	.preview {
		padding: 20px;
		display: flex;
		flex-direction: column;
		gap: 16px;
		max-width: 600px;
		margin: 0 auto;
		width: 100%;
	}
	.page-title {
		margin: 0;
		font-size: 18px;
	}
	.video-container {
		background: #000;
		border-radius: 8px;
		overflow: hidden;
	}
	.video-player {
		width: 100%;
		display: block;
	}
	.toggle-row {
		gap: 12px;
		display: flex;
		justify-content: space-between;
		align-items: center;
		background: #1e293b;
		border-radius: 10px;
		padding: 14px 18px;
	}
	.toggle-label {
		font-size: 14px;
		font-weight: 600;
	}
	.toggle-hint {
		font-size: 11px;
		color: #64748b;
		margin-top: 2px;
	}
	.toggle {
		width: 44px;
		height: 24px;
		background: #334155;
		border: none;
		border-radius: 12px;
		position: relative;
		cursor: pointer;
	}
	.toggle.active {
		background: #f97316;
	}
	.toggle:disabled {
		opacity: 0.5;
	}
	.toggle-knob {
		width: 20px;
		height: 20px;
		background: white;
		border-radius: 50%;
		position: absolute;
		top: 2px;
		left: 2px;
		transition: left 0.2s;
	}
	.toggle.active .toggle-knob {
		left: 22px;
	}
	.progress-section {
		background: #1e293b;
		border-radius: 10px;
		padding: 14px 18px;
	}
	.progress-header {
		display: flex;
		justify-content: space-between;
		font-size: 12px;
		color: #94a3b8;
		margin-bottom: 8px;
	}
	.progress-bar {
		height: 4px;
		background: #334155;
		border-radius: 2px;
	}
	.progress-fill {
		height: 4px;
		background: #f97316;
		border-radius: 2px;
		transition: width 0.3s;
	}
	.error-box {
		background: #7f1d1d;
		color: #fecaca;
		padding: 12px 14px;
		border-radius: 8px;
		font-size: 12px;
		display: flex;
		justify-content: space-between;
		align-items: center;
	}
	.link-btn.cancel {
		margin-top: 8px;
		padding: 0;
	}
	.convert-again {
		display: flex;
		gap: 8px;
		align-items: center;
		min-width: 0;
	}
	.btn.small {
		flex: none;
		padding: 6px 12px;
		font-size: 12px;
	}
	.link-btn {
		background: none;
		border: none;
		color: #fca5a5;
		cursor: pointer;
		font-size: 11px;
	}
	.saved-info {
		background: #1e293b;
		border-radius: 8px;
		padding: 14px;
	}
	.saved-label {
		font-size: 11px;
		color: #64748b;
	}
	.saved-path {
		font-size: 12px;
		color: #cbd5e1;
		font-family: monospace;
		word-break: break-all;
		margin-top: 4px;
	}
	.actions {
		display: flex;
		gap: 10px;
	}
	.btn {
		flex: 1;
		padding: 12px;
		border: none;
		border-radius: 8px;
		font-size: 14px;
		font-weight: 600;
		cursor: pointer;
	}
	.btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}
	.btn.primary {
		background: #f97316;
		color: white;
	}
	.btn.primary:hover:not(:disabled) {
		background: #ea580c;
	}
	.btn.secondary {
		background: #334155;
		color: #94a3b8;
	}
	.btn.secondary:hover:not(:disabled) {
		background: #475569;
	}
	.drive-link {
		background: #1e293b;
		border-radius: 8px;
		padding: 14px;
	}
	.link {
		font-size: 12px;
		color: #60a5fa;
		word-break: break-all;
		margin-top: 4px;
		display: block;
		background: none;
		border: none;
		cursor: pointer;
		text-align: left;
		padding: 0;
		font-family: inherit;
	}
	.link:hover {
		text-decoration: underline;
	}
</style>
