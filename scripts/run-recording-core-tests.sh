#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SDK_PATH="$(xcrun --show-sdk-path)"
TEST_BIN="$(mktemp "${TMPDIR:-/tmp}/macsnap-recording-core-tests.XXXXXX")"
trap 'rm -f "$TEST_BIN"' EXIT

swiftc \
  -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -target arm64-apple-macosx15.0 \
  -sdk "$SDK_PATH" \
  -parse-as-library \
  "$ROOT_DIR/MacSnap/AppPreferences.swift" \
  "$ROOT_DIR/MacSnap/Notifier.swift" \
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

"$TEST_BIN"
