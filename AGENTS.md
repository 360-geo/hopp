# Agent Development Guide for Hopp

## Project Overview

Hopp is an open-source pair programming app with screen sharing, remote control, and multi-user rooms. Native Apple apps (SwiftUI/AppKit) on a shared Rust engine, a Go backend, and a Rust process for screen sharing and remote control.

This is 360GEO's own version, forked from `gethopp/hopp`. Nothing goes back upstream, so don't keep code, names or structure the way they are just to stay close to it.

## This Repository Is Public

It has to stay public (AGPL-3.0), and so do its commits, pull requests, releases and CI logs. Never put in any of them:

- Names of colleagues or customers, email addresses, or what was said or seen in someone's call. In tests, examples and comments use Alice and Bob, and `example.com`. Describe a bug by what happens, not by who had it.
- Addresses of our servers (host names, IPs, Tailscale names), ids of users or rooms, or pieces of real logs.
- Secrets. They live in GitHub Actions secrets and the server's `.env`.

Hopp sends no telemetry: no analytics, error reporting or notifications to outside services. Don't add any.

## Directory Structure

- `backend/` — Go API server (Echo, PostgreSQL, Redis)
- `core/` — Rust screen capture/remote control process (`hopp_core`), which the Mac app runs
- `engine/` — Rust engine shared by the Apple apps (UniFFI): backend API, signalling, calls
- `apple/` — native apps: `macOS/` (menu bar app), `iOS/` (iPhone), `Shared/`; Xcode project generated from `project.yml` (XcodeGen)
- `web-app/` — React web application
- `docs/` — Astro documentation site

## Tech Stack

- **Monorepo**: Yarn 4 workspaces, Node.js v20, Taskfile as primary entrypoint
- **Backend**: Go 1.25, Echo, PostgreSQL, Redis, GORM, JWT auth, Stripe, LiveKit server SDK
- **Apple apps**: Swift, SwiftUI + AppKit (Mac), CallKit (iPhone); XcodeGen
- **Engine**: Rust, UniFFI bindings for Swift; LiveKit on iPhone, signalling only on the Mac
- **Core**: Rust — screen capture, remote input, LiveKit streaming, camera window and screensharing window (winit + iced + wgpu, native OS windows)
- **Web App**: React + TypeScript, Vite, TanStack Query, Radix + Headless UI, Tailwind

## Commands

All commands use [Taskfile](https://taskfile.dev). Run `task --list` in any directory to see available tasks.

Do not run these as an agent — they require user interaction in a terminal/desktop.

**Backend:** `cd backend && task run` / `task test`
**Core:** `cd core && cargo build` / `cargo test` / `cargo fmt`
**Engine:** `cd engine && cargo test`; `engine/scripts/build-apple.sh` builds the XCFramework and Swift bindings for `apple/`
**Apple apps:** `cd apple && xcodegen generate`, then build the `HoppMac` or `Hopp` (iPhone) scheme with Xcode or `xcodebuild`
**Web App:** `cd web-app && yarn dev` / `yarn build`

## IPC Architecture

```
Mac app (Swift)  ←→  Engine (Rust, UniFFI)  ←→  Backend (REST + websocket)
      ↕
Core process (Rust, hopp_core in Contents/MacOS)
```

- **App ↔ Engine**: UniFFI; generated Swift in `apple/HoppEngine/hopp_engine.swift`. Events come in through `EngineListener`.
- **App ↔ Core**: `socket_lib` — Unix socket, length-prefixed JSON. All message variants in `core/socket_lib/src/lib.rs` (`enum Message`); the Swift mirror is `apple/macOS/Core/CoreMessage.swift`, the process `apple/macOS/Core/CoreProcess.swift`.

### Adding a new IPC message

1. Add variant to `enum Message` in `core/socket_lib/src/lib.rs`
2. If it's a response, add to `Message::is_response()`
3. Handle in `core/src/lib.rs` (`handle_message` or `user_event`)
4. Mirror it in `apple/macOS/Core/CoreMessage.swift` and handle it in `MacModel`

## Code Style

- **JS/TS:** Prettier (120 cols). Pre-commit runs automatically.
- **Rust:** `cargo fmt` per crate (`core/`, `engine/`).
- **Go:** `gofmt` + `golangci-lint` (config: `.golangcli.yml`; linters: `govet`, `ineffassign`, `unused`, `staticcheck`).
- **TS imports:** Use `@` alias → `src/` (configured in Vite for `web-app/`)
- **Frontend security:** Prefer normal React bindings; avoid `dangerouslySetInnerHTML`; use `new URL()` / `URLSearchParams` over string concatenation for URLs.

## Testing

- **Go:** Integration tests in `backend/test/integration/`
- **Rust:** Unit tests + visual integration tests in `core/tests/`
- **Frontend:** Linting + typechecking (no unit test runner configured)

## Key Conventions

- API contract: `backend/api-files/openapi.yaml` (OpenAPI); type-safe clients generated from it
- IPC contract: `socket_lib::Message` enum + Swift mirror in `apple/macOS/Core/CoreMessage.swift`
- Desktop is macOS on Apple silicon; core still carries Windows/Linux code from upstream
- Local dev uses mkcert HTTPS certs
- `hopp_core` is copied into the Mac app's `Contents/MacOS` and signed with it (`apple/macOS/embed-core.sh`)
