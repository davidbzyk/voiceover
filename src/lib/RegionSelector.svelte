<script lang="ts">
	import {
		computeContainedImageRect,
		mapSelectionToSource,
		type RegionRect
	} from './recorder.svelte';

	const MIN_SELECTION = 50; // minimum CSS pixels to avoid accidental micro-selections

	let {
		screenshotUrl,
		sourceWidth,
		sourceHeight,
		onSelect,
		onCancel
	}: {
		screenshotUrl: string;
		sourceWidth?: number;
		sourceHeight?: number;
		onSelect: (rect: RegionRect) => void;
		onCancel: () => void;
	} = $props();

	let containerEl: HTMLDivElement | undefined = $state();
	let imgEl: HTMLImageElement | undefined = $state();
	let containerW = $state(0);
	let containerH = $state(0);
	let imgNaturalW = $state(0);
	let imgNaturalH = $state(0);
	let isDragging = $state(false);
	let startX = $state(0);
	let startY = $state(0);
	let currentX = $state(0);
	let currentY = $state(0);
	let hasSelection = $state(false);

	// Rendered rectangle of the screenshot inside the overlay (preserves exact aspect ratio — never stretches)
	const imgRect = $derived(
		computeContainedImageRect(
			containerW,
			containerH,
			sourceWidth || imgNaturalW,
			sourceHeight || imgNaturalH
		)
	);

	// Normalized selection rect in overlay coordinates (clamped to imgRect)
	const selRect = $derived({
		x: Math.min(startX, currentX),
		y: Math.min(startY, currentY),
		width: Math.abs(currentX - startX),
		height: Math.abs(currentY - startY)
	});

	// Selection mapped to exact source Retina pixels (even-aligned for video encoders)
	const sourceSelRect = $derived(
		mapSelectionToSource(
			{
				x: selRect.x - imgRect.x,
				y: selRect.y - imgRect.y,
				width: selRect.width,
				height: selRect.height
			},
			imgRect.width,
			imgRect.height,
			sourceWidth || imgNaturalW,
			sourceHeight || imgNaturalH
		)
	);

	function updateContainerSize() {
		if (!containerEl) return;
		const nextW = containerEl.clientWidth;
		const nextH = containerEl.clientHeight;
		if (nextW !== containerW || nextH !== containerH) {
			containerW = nextW;
			containerH = nextH;
			// Overlay selection coordinates belong to the previous imgRect; clear them on
			// resize so a shifted letterbox cannot produce negative/out-of-bounds source coords.
			isDragging = false;
			hasSelection = false;
		}
	}

	function handleImageLoad() {
		if (imgEl) {
			imgNaturalW = imgEl.naturalWidth;
			imgNaturalH = imgEl.naturalHeight;
		}
		updateContainerSize();
	}

	function clampToImage(clientX: number, clientY: number): { x: number; y: number } {
		if (!containerEl) return { x: 0, y: 0 };
		const rect = containerEl.getBoundingClientRect();
		const relX = clientX - rect.left;
		const relY = clientY - rect.top;
		return {
			x: Math.max(imgRect.x, Math.min(relX, imgRect.x + imgRect.width)),
			y: Math.max(imgRect.y, Math.min(relY, imgRect.y + imgRect.height))
		};
	}

	function handleKeydown(e: KeyboardEvent) {
		if (e.key === 'Escape') {
			e.preventDefault();
			onCancel();
		}
	}

	function handleMouseDown(e: MouseEvent) {
		updateContainerSize();
		if (imgRect.width === 0 || imgRect.height === 0) return;
		const pt = clampToImage(e.clientX, e.clientY);
		startX = pt.x;
		startY = pt.y;
		currentX = pt.x;
		currentY = pt.y;
		isDragging = true;
		hasSelection = false;
	}

	function handleMouseMove(e: MouseEvent) {
		if (!isDragging) return;
		const pt = clampToImage(e.clientX, e.clientY);
		currentX = pt.x;
		currentY = pt.y;
	}

	function handleMouseUp() {
		if (!isDragging) return;
		isDragging = false;

		if (selRect.width < MIN_SELECTION || selRect.height < MIN_SELECTION) {
			hasSelection = false;
			return;
		}
		hasSelection = true;
	}

	function confirmSelection() {
		if (
			!hasSelection ||
			sourceSelRect.x < 0 ||
			sourceSelRect.y < 0 ||
			sourceSelRect.width < 2 ||
			sourceSelRect.height < 2
		) {
			return;
		}
		onSelect(sourceSelRect);
	}
</script>

<svelte:window onkeydown={handleKeydown} onresize={updateContainerSize} />

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div
	class="region-overlay"
	bind:this={containerEl}
	onmousedown={handleMouseDown}
	onmousemove={handleMouseMove}
	onmouseup={handleMouseUp}
>
	<img
		bind:this={imgEl}
		src={screenshotUrl}
		alt="Screen capture"
		class="screenshot"
		style={imgRect.width > 0 ? `left:${imgRect.x}px; top:${imgRect.y}px; width:${imgRect.width}px; height:${imgRect.height}px;` : ''}
		onload={handleImageLoad}
		draggable="false"
	/>

	<!-- Semi-transparent dark overlay (cutout effect is produced by the selection-cutout element below) -->
	<div class="dimmer"></div>

	{#if (isDragging || hasSelection) && selRect.width > 0 && selRect.height > 0}
		<!-- Bright cutout showing the selected region -->
		<div
			class="selection-cutout"
			style="left:{selRect.x}px; top:{selRect.y}px; width:{selRect.width}px; height:{selRect.height}px;"
		>
			<img
				src={screenshotUrl}
				alt=""
				class="cutout-img"
				style="width:{imgRect.width}px; height:{imgRect.height}px; left:{imgRect.x - selRect.x}px; top:{imgRect.y - selRect.y}px;"
				draggable="false"
			/>
		</div>

		<!-- Selection border -->
		<div
			class="selection-border"
			style="left:{selRect.x}px; top:{selRect.y}px; width:{selRect.width}px; height:{selRect.height}px;"
		></div>

		<!-- Dimensions label (shows actual output pixel resolution) -->
		<div
			class="dimensions"
			style="left:{selRect.x + selRect.width / 2}px; top:{selRect.y + selRect.height + 8}px;"
		>
			{sourceSelRect.width} &times; {sourceSelRect.height}
		</div>
	{/if}

	{#if hasSelection && !isDragging}
		<!-- stopPropagation prevents mousedown from bubbling to the overlay and starting a new drag -->
		<div
			class="actions"
			style="left:{selRect.x + selRect.width / 2}px; top:{selRect.y < 56 ? selRect.y + selRect.height + 8 : selRect.y - 48}px;"
			onmousedown={(e) => e.stopPropagation()}
		>
			<button class="action-btn confirm" onclick={confirmSelection}>Record Region</button>
			<button class="action-btn cancel" onclick={onCancel}>Cancel</button>
		</div>
	{/if}

	{#if !isDragging && !hasSelection}
		<div class="instructions">
			Click and drag to select a region &middot; Press Escape to cancel
		</div>
	{/if}
</div>

<style>
	.region-overlay {
		position: fixed;
		inset: 0;
		z-index: 9999;
		cursor: crosshair;
		overflow: hidden;
		background: #020617;
	}

	.screenshot {
		position: absolute;
		object-fit: contain;
		pointer-events: none;
		user-select: none;
	}

	.dimmer {
		position: absolute;
		inset: 0;
		background: rgba(0, 0, 0, 0.5);
		pointer-events: none;
	}

	.selection-cutout {
		position: absolute;
		overflow: hidden;
		pointer-events: none;
		z-index: 1;
	}

	.cutout-img {
		position: absolute;
		object-fit: fill;
		pointer-events: none;
		user-select: none;
	}

	.selection-border {
		position: absolute;
		border: 2px solid #3b82f6;
		border-radius: 2px;
		pointer-events: none;
		z-index: 2;
		box-shadow: 0 0 0 1px rgba(0, 0, 0, 0.3);
	}

	.dimensions {
		position: absolute;
		transform: translateX(-50%);
		background: rgba(0, 0, 0, 0.75);
		color: #e2e8f0;
		padding: 4px 10px;
		border-radius: 4px;
		font-size: 12px;
		font-variant-numeric: tabular-nums;
		pointer-events: none;
		z-index: 3;
		white-space: nowrap;
	}

	.actions {
		position: absolute;
		transform: translateX(-50%);
		display: flex;
		gap: 8px;
		z-index: 3;
	}

	.action-btn {
		padding: 8px 16px;
		border-radius: 6px;
		border: none;
		font-size: 13px;
		font-weight: 600;
		cursor: pointer;
		transition: background 0.15s;
	}

	.action-btn.confirm {
		background: #3b82f6;
		color: white;
	}
	.action-btn.confirm:hover {
		background: #2563eb;
	}

	.action-btn.cancel {
		background: #334155;
		color: #94a3b8;
	}
	.action-btn.cancel:hover {
		background: #475569;
		color: #f1f5f9;
	}

	.instructions {
		position: absolute;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		background: rgba(0, 0, 0, 0.75);
		color: #e2e8f0;
		padding: 12px 24px;
		border-radius: 8px;
		font-size: 14px;
		pointer-events: none;
		z-index: 3;
		white-space: nowrap;
	}
</style>
