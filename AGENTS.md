# OpenPulse Project Rules

OpenPulse is a native macOS menu bar app with an iOS companion target (SwiftUI, Swift 6.2, macOS 26+) that unifies token consumption and quota tracking across AI coding assistants: Claude Code, Codex, GitHub Copilot, and Gemini Code Assist (Antigravity).

## Source Of Truth

- `project.yml` is authoritative for targets, schemes, deployment versions, build settings, and test targets. Regenerate `OpenPulse.xcodeproj` with `xcodegen generate` only when `project.yml` changes.
- The architecture section below is orientation, not an inventory. Inspect the touched source and its callers before relying on it; it can lag the code.

## Scope And Safety

- Treat SwiftData models, migrations, Keychain access, OAuth credentials, file-system watchers, polling, and concurrency as higher-risk areas; inspect the active code path and use proportionate verification.
- Never print, copy, or commit credentials, tokens, or private local-tool data.
- Preserve unrelated changes and avoid updating generated Xcode project files directly when the corresponding `project.yml` change is required.

## Verification

- For standard work, choose the narrowest relevant scheme or test target declared in `project.yml`.
- A build, unit test, Simulator check, and runtime credential/API validation are distinct evidence; report precisely what ran.

## Build

No Makefile or npm; `scripts/` holds helper tooling, not build steps. Command-line builds follow Xcode Command Line below. No linter is configured; `project.yml` sets `SWIFT_STRICT_CONCURRENCY = complete`.

## Xcode Command Line

Applies to every command-line `xcodebuild` build, run, or test, from any agent. It restates the global `xcode-concurrency` skill for agents that do not load it (Gemini/Antigravity in T3); if the skill is available, it wins.

- Simulator (iPhone and widget targets): use only the standing `OpenPulse` Simulator, found by exact name in `xcrun simctl list devices -j`, and pass its UDID in `-destination`. If it is missing, create it once: `xcrun simctl create OpenPulse "<current iPhone Pro device type>" <latest iOS runtime>`. Never use a generic device such as `iPhone 18 Pro`, or another project's Simulator. Only when another task is already using it, create a temporary `OpenPulse-<task>` Simulator and delete it with `xcrun simctl delete <UDID>` when the task ends. Never delete `OpenPulse`.
- DerivedData lives only under `.worktree/DerivedData/<slot>` of the primary checkout: `sim` for macOS and Simulator build/run/test, `device` for physical devices, `wt-<name>` for a worktree at `.worktree/<name>`, `tmp-<task>` only while the needed slot is busy (`pgrep -fl "$REPO/.worktree/DerivedData/<slot>"`). Never put DerivedData anywhere else, never omit `-derivedDataPath`, and never pass `.worktree/DerivedData` itself.
- Use this shape for `build`; do not drop any argument from `-derivedDataPath` on, except as listed below it:

  ```bash
  REPO=~/Developer/Mine/OpenPulse   # primary checkout, even when building from a worktree
  ROOT=<checkout being built>   # $REPO or $REPO/.worktree/<name>
  DD="$REPO/.worktree/DerivedData/<slot>"
  MAP="$ROOT=/^wt $DD=/^dd"
  xcodebuild build -project "$ROOT/OpenPulse.xcodeproj" -scheme <Scheme> \
    -destination "<platform=macOS | id=Simulator UDID (iPhone schemes)>" \
    -derivedDataPath "$DD" \
    -clonedSourcePackagesDirPath "$REPO/.worktree/SourcePackages" \
    COMPILATION_CACHE_ENABLE_CACHING=YES \
    COMPILATION_CACHE_CAS_PATH="$HOME/Library/Developer/Xcode/DerivedData/CompilationCache.noindex" \
    COMPILATION_CACHE_LIMIT_SIZE=30G \
    SWIFT_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PREFIX_MAPPING=YES \
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
    SWIFT_OTHER_PREFIX_MAPPINGS="$MAP" CLANG_OTHER_PREFIX_MAPPINGS="$MAP" \
    COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO
  ```

  - When building a binary to debug in `lldb`, or testing code that reads repository files through `#filePath`: drop the `*_ENABLE_PROJECT_PREFIX_MAPPING` and `*_OTHER_PREFIX_MAPPINGS` lines, which rewrite those paths.
  - `archive` and builds that ship: also drop the `*_ENABLE_PREFIX_MAPPING` and index lines, so dSYMs keep real paths.
- Result bundles go outside the repository (for example `$TMPDIR/OpenPulse-<task>.xcresult`) and are deleted once the results are reported.
- When your task ends, delete the `tmp-<task>` slot and temporary Simulator you created, by their exact paths and UDIDs. Do not delete the shared compilation cache or `.worktree/SourcePackages`.

## Architecture

### Entry Point & Global State

- **`OpenPulse/App/OpenPulseApp.swift`** — `@main` entry; defines `MenuBarExtra` (popover) + `Window` (main dashboard) scenes.
- **`OpenPulse/App/AppStore.swift`** — `@Observable` singleton holding active tab, SwiftData `ModelContainer`, and reference to `DataSyncService`. Injected via `.environment`.

### Data Flow

```
AppStore.startSync()
  → DataSyncService.start()
    → Parallel actor parsers (one per tool)
      → SessionRecord / QuotaRecord / DailyStatsRecord → SwiftData
        → @Query views update reactively
```

### Parser Layer (`OpenPulse/Data/Parsers/`)

Each tool has a dedicated `actor` (thread-safe, no locks). Three integration patterns:

1. **Local file parsers** — `ClaudeCodeParser` (JSONL files at `~/.claude/projects/`), `CodexParser` (SQLite at `~/.codex/state_5.sqlite`), `AntigravityParser` (markdown at `~/.gemini/antigravity/brain/`)
2. **REST API clients** — `CopilotAPIClient` (GitHub internal API)
3. **Hybrid** — `AntigravityParser` reads local files for sessions + calls Google OAuth API for quota

`DataSyncService` orchestrates all parsers, manages FSEvents watchers for local files, and runs staggered per-tool polling timers (configurable per tool in Settings).

### Persistence (`OpenPulse/Data/Persistence/`)

SwiftData `@Model` types: `SessionRecord`, `QuotaRecord`, `DailyStatsRecord`. Views use `@Query` directly — no intermediate ViewModels.

### Credentials

`KeychainService` is the only place credentials are stored/read. Service name: `com.fanyu.openpulse`. OAuth tokens are resolved via fallback chain: local tool config file → Keychain.

### Key Model

- **`Tool`** (`OpenPulse/Models/Tool.swift`) — Single source of truth for each tool's display name, symbol, logo, accent color, auth kind and `isQuotaOnly`.

## Adding a New Tool

1. Add a case to `Tool` enum with metadata.
2. Create a new `actor` parser in `OpenPulse/Data/Parsers/` following existing patterns.
3. Register the parser in `DataSyncService.start()`.
4. Add any required Keychain credential lookup in `KeychainService` or the parser itself.
5. Add brand logo to `Assets.xcassets`.
