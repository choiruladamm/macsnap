#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEV_DIR="$(xcode-select -p)"
SDK_PATH="$(xcrun --show-sdk-path)"
PLUGIN_PATH="$DEV_DIR/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
TEST_BIN="$(mktemp "${TMPDIR:-/tmp}/macsnap-recording-core-tests.XXXXXX")"
trap 'rm -f "$TEST_BIN"' EXIT

swiftc \
  -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -target arm64-apple-macosx15.0 \
  -sdk "$SDK_PATH" \
  -plugin-path "$PLUGIN_PATH" \
  -parse-as-library \
  "$ROOT_DIR/MacSnap/AppPreferences.swift" \
  "$ROOT_DIR/MacSnap/Notifier.swift" \
  "$ROOT_DIR/MacSnap/Clipboard.swift" \
  "$ROOT_DIR/MacSnap/SaveFolderValidationError.swift" \
  "$ROOT_DIR/MacSnap/SaveFolder.swift" \
  "$ROOT_DIR/MacSnap/SaveFolderStore.swift" \
  "$ROOT_DIR/MacSnap/ScreenPermission.swift" \
  "$ROOT_DIR/MacSnap/BarcodeReader.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingSourceMode.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingFrameRate.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingFileNaming.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEventLog.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCoordinateMapper.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelineClock.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEventLogWriter.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelineSegment.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomSensitivity.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomFocusPoint.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomFocusKeyframe.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomSegment.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomPlannerConfig.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomPlanner.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/CameraRect.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/CriticallyDampedSpring.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomCameraTimeline.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCursorSize.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCursorStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/CursorFrameState.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/CursorTimeline.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingFrameStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportCodec.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportResolution.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportConfig.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTrimRange.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportFormat.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingGIFExportConfig.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingFrameBackgroundPreset.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEditProjectError.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEditProject.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelineEditor.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/CursorVectorRenderer.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/RecordingRenderPlan.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/RecordingFrameRenderer.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/RecordingVideoCompositionInstruction.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/RecordingVideoCompositor.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/RecordingVideoCompositionBuilder.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingExportError.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingExportResult.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingExportTempCleanup.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingExporter.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingGIFExporter.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopPhase.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopPanel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopHoverTracker.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopNotice.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopCardBackground.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopExportOptions.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopPreview.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopController.swift" \
  "$ROOT_DIR/MacSnap/Recording/InputMonitoringPermission.swift" \
  "$ROOT_DIR/MacSnap/Recording/MicrophonePermission.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingState.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingSourceTarget.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingSourceResolver.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingAreaOverlayController.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingWindowPickerController.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingCountdownController.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingEventMonitor.swift" \
  "$ROOT_DIR/MacSnap/Recording/ScreenRecordingSession.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingCoordinator.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDPanel.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingSurfaceEnvironment.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDButtonStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDBackground.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDStatusView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDDiscardConfirmation.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDHostView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDController.swift" \
  "$ROOT_DIR/MacSnap/Recording/MenuBarLabel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorWindow.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorCoordinator.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorExportPhase.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineThumbnails.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingAudioWaveformGenerator.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingPlayerRepresentable.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingPreviewStageView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTransportBarView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingZoomSegmentBlockView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorInspectorView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorShortcutsView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingExportSheetView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorWorkspaceView.swift" \
  "$ROOT_DIR/MacSnap/Library/CaptureKind.swift" \
  "$ROOT_DIR/MacSnap/Library/DetectedBarcode.swift" \
  "$ROOT_DIR/MacSnap/Library/CaptureItem.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryFilter.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryScanner.swift" \
  "$ROOT_DIR/MacSnap/Library/ThumbnailCache.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryFileError.swift" \
  "$ROOT_DIR/MacSnap/Library/TrashedCapture.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryFileOperations.swift" \
  "$ROOT_DIR/MacSnap/Menu/MenuThumbnailRenderer.swift" \
  "$ROOT_DIR/scripts/test-recording-core.swift" \
  -o "$TEST_BIN"

"$TEST_BIN" "$@"
