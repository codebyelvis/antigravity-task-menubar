#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
mkdir -p "$BUILD_DIR"

CORE_SOURCES=(
  "$ROOT_DIR/Sources/Core/Models.swift"
  "$ROOT_DIR/Sources/Core/HUDLayout.swift"
  "$ROOT_DIR/Sources/Core/SidebarOverlayMatcher.swift"
  "$ROOT_DIR/Sources/Core/LocalDBObserver.swift"
  "$ROOT_DIR/Sources/Core/StateReconciler.swift"
  "$ROOT_DIR/Sources/Core/StateStore.swift"
  "$ROOT_DIR/Sources/Core/StateCoordinator.swift"
  "$ROOT_DIR/Sources/Core/HookHandler.swift"
)

APP_SOURCES=(
  "${CORE_SOURCES[@]}"
  "$ROOT_DIR/Sources/App/BadgeRenderer.swift"
  "$ROOT_DIR/Sources/App/FloatingHUDController.swift"
  "$ROOT_DIR/Sources/App/SidebarRowOverlayController.swift"
  "$ROOT_DIR/Sources/App/MenuBarController.swift"
  "$ROOT_DIR/Sources/App/main.swift"
)

echo "[build] Compiling native agy-task-menubar binary..."
swiftc -O -warnings-as-errors \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework CoreText \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  -lsqlite3 \
  "${APP_SOURCES[@]}" \
  -o "$BUILD_DIR/agy-task-menubar"

chmod +x "$BUILD_DIR/agy-task-menubar"
codesign --force --sign - --identifier com.elvis.agy-task-menubar "$BUILD_DIR/agy-task-menubar" >/dev/null 2>&1 || true
echo "[build] Built: $BUILD_DIR/agy-task-menubar"
