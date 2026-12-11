#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEV_DIR="$(xcode-select -p)"
SDK_PATH="$(xcrun --show-sdk-path)"
PLUGIN_PATH="$DEV_DIR/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
# Stable path under the ignored build/ dir: Vision's one-time per-executable model setup
# (~30-60 s on first OCR) then stays warm across runs.
TEST_BIN="$ROOT_DIR/build/recording-core-tests/macsnap-recording-core-tests"
mkdir -p "$(dirname "$TEST_BIN")"
# One build+run at a time per checkout, so parallel runs don't overwrite the binary.
# A lock left by a killed run is reclaimed once its pid is gone.
LOCK_DIR="$ROOT_DIR/build/recording-core-tests/run.lock"
until mkdir "$LOCK_DIR" 2>/dev/null; do
  LOCK_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [[ -n "$LOCK_PID" ]] && ! kill -0 "$LOCK_PID" 2>/dev/null; then
    rm -rf "$LOCK_DIR"
    continue
  fi
  sleep 1
done
echo $$ > "$LOCK_DIR/pid"
SCROLL_TIMING_BIN="$(mktemp "${TMPDIR:-/tmp}/macsnap-scroll-timing.XXXXXX")"
trap 'rm -rf "$LOCK_DIR"; rm -f "$SCROLL_TIMING_BIN"' EXIT

# MACSNAP_TESTS_OPTIMIZE=1 builds with -O (Release-like) for benchmark numbers; default is -Onone.
OPT_FLAGS=(-Onone -DDEBUG)
if [[ "${MACSNAP_TESTS_OPTIMIZE:-0}" == "1" ]]; then
  OPT_FLAGS=(-O)
fi

swiftc \
  "${OPT_FLAGS[@]}" \
  -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -DMACSNAP_RENDER_METRICS \
  -target arm64-apple-macosx15.0 \
  -sdk "$SDK_PATH" \
  -plugin-path "$PLUGIN_PATH" \
  -parse-as-library \
  "$ROOT_DIR/MacSnap/DefaultShortcutSpec.swift" \
  "$ROOT_DIR/MacSnap/DefaultShortcutCatalog.swift" \
  "$ROOT_DIR/MacSnap/AppPreferences.swift" \
  "$ROOT_DIR/MacSnap/Notifier.swift" \
  "$ROOT_DIR/MacSnap/Clipboard.swift" \
  "$ROOT_DIR/MacSnap/SaveFolderValidationError.swift" \
  "$ROOT_DIR/MacSnap/SaveFolder.swift" \
  "$ROOT_DIR/MacSnap/SaveFolderStore.swift" \
  "$ROOT_DIR/MacSnap/ScreenPermission.swift" \
  "$ROOT_DIR/MacSnap/BarcodeReader.swift" \
  "$ROOT_DIR/MacSnap/ScrollCapture/Core/ScrollStitcherConfig.swift" \
  "$ROOT_DIR/MacSnap/ScrollCapture/Core/ScrollStitchAppendResult.swift" \
  "$ROOT_DIR/MacSnap/ScrollCapture/Core/ScrollRowSignatures.swift" \
  "$ROOT_DIR/MacSnap/ScrollCapture/Core/ScrollStitcher.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingSourceMode.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCaptureFilterOptions.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCaptureAppDescriptor.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCaptureWindowDescriptor.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCaptureFilterSelection.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCaptureFilterPlanner.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingAreaBorderGeometry.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingMicSilenceDetector.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingMicWarningState.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingHUDWarningKinds.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingDiskSpaceStatus.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingDiskSpacePolicy.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCountdownDuration.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingAreaAspectPreset.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingAreaResizeHandle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingAreaGeometry.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingAreaMemory.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingWindowPickerCycle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingFrameRate.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ParsedRecordingFileName.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingFileNaming.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEventLog.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingShortcutModifiers.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingShortcutFormatter.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ShortcutOverlayState.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ShortcutOverlayTimeline.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCoordinateMapper.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelineClock.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEventLogWriter.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingAccessibilitySampler.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelineSegment.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomSensitivity.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomFocusPoint.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomFocusKeyframe.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomSegment.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomPlannerConfig.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/ZoomActionOutcome.swift" \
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
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportFormatting.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportSizeEstimator.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingGIFExportConfig.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportAspect.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingReframeGeometry.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingReframeTimeline.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportSourceInfo.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportPresetPlan.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportPreset.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingCustomExportPreset.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportPresetID.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingExportPresetStore.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingFrameBackgroundPreset.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEditProjectError.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingEditProject.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelineEditor.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingZoomTrackGeometry.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelineZoomGeometry.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingTimelinePlayheadFollow.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingIdleRange.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingIdleDetector.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingPacingMode.swift" \
  "$ROOT_DIR/MacSnap/Recording/Core/RecordingPacingPlan.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/CursorVectorRenderer.swift" \
  "$ROOT_DIR/MacSnap/Recording/Render/ShortcutOverlayRenderer.swift" \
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
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopPendingAction.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopPanel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopEdits.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopHoverTracker.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopNotice.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopCardBackground.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopExportOptions.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopPreview.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopPhaseFooter.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Export/RecordingPostStopController.swift" \
  "$ROOT_DIR/MacSnap/Recording/InputMonitoringPermission.swift" \
  "$ROOT_DIR/MacSnap/Recording/AccessibilityPermission.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingAccessibilityQuery.swift" \
  "$ROOT_DIR/MacSnap/Recording/MicrophonePermission.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingState.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingSourceTarget.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingSourceResolver.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDPanel.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingSurfaceEnvironment.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDButtonStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDBackground.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDStatusView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDDiscardConfirmation.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingDiskSpaceWarningView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDMicWarningView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDHostView.swift" \
  "$ROOT_DIR/MacSnap/Recording/HUD/RecordingHUDController.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingAudioInputDevice.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingMicLevelMeter.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingMicrophoneAvailability.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarSessionModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarState.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingPrimaryActionButtonStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarToggleButtonStyle.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingMicLevelBarsView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarModePicker.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarCountdownMenuContent.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarOptionsMenuContent.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarMicMenuContent.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarMicUnavailableMenuContent.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarMicControl.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarHostView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarPanel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Toolbar/RecordingToolbarController.swift" \
  "$ROOT_DIR/MacSnap/Shelf/ShelfEdge.swift" \
  "$ROOT_DIR/MacSnap/Shelf/ShelfLayout.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaOverlayModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaSizePillView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaInlineBarView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaInitialPromptView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaCanvasView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaBorderModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaBorderView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaBorderHostView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Area/RecordingAreaBorderPanel.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingAreaBorderController.swift" \
  "$ROOT_DIR/MacSnap/Recording/WindowPicker/RecordingWindowPickerBadgeView.swift" \
  "$ROOT_DIR/MacSnap/Recording/WindowPicker/RecordingWindowPickerHintView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Countdown/RecordingCountdownModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Countdown/RecordingCountdownView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Countdown/RecordingCountdownHostView.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingAreaOverlayController.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingWindowPickerController.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingCountdownController.swift" \
  "$ROOT_DIR/MacSnap/Recording/NSPanel+KeyFocus.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingEventMonitor.swift" \
  "$ROOT_DIR/MacSnap/Recording/ScreenRecordingSession.swift" \
  "$ROOT_DIR/MacSnap/Recording/RecordingCoordinator.swift" \
  "$ROOT_DIR/MacSnap/Recording/MenuBarLabel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorWindow.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorOpenDecision.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorCoordinator.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryWindow.swift" \
  "$ROOT_DIR/MacSnap/WindowActivation.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorExportPhase.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingWaveformStatus.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineThumbnails.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingAudioWaveformGenerator.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorModel.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingPlayerRepresentable.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingPreviewStatusBadgesView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingPreviewFocusReticleView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingPreviewFocusOverlayView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingPreviewStageView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTransportTimecodeView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTransportBarView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingZoomSegmentBlockView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelinePlayheadView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineScrollState.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineVisibleWindow.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineTiledTrack.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineFrameCache.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineFilmstripTileView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineZoomControlsView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineScrubberAccessibilityModifier.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineRulerView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineVideoStripView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineAudioWaveformView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineZoomTrackView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingTimelineView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorInspectorView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorShortcutsView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingExportSegmentedControl.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorSwitchAlertModifier.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingExportSheetView.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorDeleteContext.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorDeleteCommand.swift" \
  "$ROOT_DIR/MacSnap/Recording/Editor/RecordingEditorWorkspaceView.swift" \
  "$ROOT_DIR/MacSnap/Library/CaptureKind.swift" \
  "$ROOT_DIR/MacSnap/Library/DetectedBarcode.swift" \
  "$ROOT_DIR/MacSnap/Library/FinderTag.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryLayout.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryLayoutMode.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryCaptureTitleFormatter.swift" \
  "$ROOT_DIR/MacSnap/Library/CaptureItem.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryOpenPlan.swift" \
  "$ROOT_DIR/MacSnap/Library/CaptureDateGroup.swift" \
  "$ROOT_DIR/MacSnap/Library/LibrarySortOrder.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryFilter.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryScanner.swift" \
  "$ROOT_DIR/MacSnap/Library/ReloadCoalescer.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryFolderWatcher.swift" \
  "$ROOT_DIR/MacSnap/Library/ThumbnailCache.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryFileError.swift" \
  "$ROOT_DIR/MacSnap/Library/TrashedCapture.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryFileOperations.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryHoverActionBar.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryTagDotsView.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryRenameField.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryItemContextMenu.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryDateSectionHeader.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryGridItem.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryListRow.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryListView.swift" \
  "$ROOT_DIR/MacSnap/Library/LibraryEmptyView.swift" \
  "$ROOT_DIR/MacSnap/Menu/MenuThumbnailRenderer.swift" \
  "$ROOT_DIR/MacSnap/Settings/SettingsLayout.swift" \
  "$ROOT_DIR/MacSnap/Settings/RecordingCursorAndEventsSettingsSection.swift" \
  "$ROOT_DIR/MacSnap/Redact/Core/SensitiveTextKind.swift" \
  "$ROOT_DIR/MacSnap/Redact/Core/SensitiveTextMatch.swift" \
  "$ROOT_DIR/MacSnap/Redact/Core/SensitiveTextRules.swift" \
  "$ROOT_DIR/MacSnap/Redact/Core/SensitiveRegion.swift" \
  "$ROOT_DIR/MacSnap/Redact/Core/SensitiveRegionDetector.swift" \
  "$ROOT_DIR/scripts/scroll-stitch-fixtures.swift" \
  "$ROOT_DIR/scripts/test-recording-core.swift" \
  -o "$TEST_BIN"

"$TEST_BIN" "$@"

# Scroll stitcher timing (#95) on optimized code, as the app ships in Release. Full runs only.
if [[ $# -eq 0 ]]; then
  swiftc \
    -O \
    -swift-version 6 \
    -default-isolation MainActor \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -target arm64-apple-macosx15.0 \
    -sdk "$SDK_PATH" \
    -parse-as-library \
    "$ROOT_DIR"/MacSnap/ScrollCapture/Core/*.swift \
    "$ROOT_DIR/scripts/scroll-stitch-fixtures.swift" \
    "$ROOT_DIR/scripts/scroll-stitch-timing.swift" \
    -o "$SCROLL_TIMING_BIN"
  "$SCROLL_TIMING_BIN"
fi
