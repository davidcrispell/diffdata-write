#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/cache
export SWIFT_MODULECACHE_PATH="$PWD/build/cache" CLANG_MODULE_CACHE_PATH="$PWD/build/cache"
export MACOSX_DEPLOYMENT_TARGET=14.0 TMPDIR="$PWD/build/"
swiftc -D TESTING -swift-version 5 -module-cache-path "$SWIFT_MODULECACHE_PATH" -parse-as-library Sources/{Writing,Records,SharedCapture,ChatHistory,Histories,Codex,CodexHooks,Replies,DesktopReplies,ClaudeReplies,ClaudeExchange,ClaudeTranscript,Fields,Documents,Health,Project,SetupFile,SetupAccess,Diagnostics,SpeechAudio,Speakers,Calls,SafariAudio,Recorder,Window}.swift Tests/Checks.swift -o build/Checks
exec build/Checks "$@"
