# Hopp

Pair programming with screen sharing, remote control and rooms: native Mac and iPhone apps, on your own server.

This is 360GEO's fork of [Hopp](https://github.com/gethopp/hopp) by Costa Alexoglou and Iason Paraskevopoulos, which it left in November 2026. The two have gone their own way since: the Tauri desktop app made way for native apps, and changes don't go back upstream.

<p align="center">
  <img src="./docs/src/assets/view.png" alt="A shared screen in Hopp" width="800" />
</p>

## Get it

- **Mac** (Apple silicon, macOS 14 or later): [Hopp.dmg of the latest release](https://github.com/360-geo/hopp/releases/latest/download/Hopp.dmg). It updates itself.
- **iPhone**: through TestFlight, by invitation.
- **Server**: `selfhost/` has a Docker Compose setup with Postgres, Redis, LiveKit and Caddy. See [self-hosting](docs/src/content/docs/open-source/self-hosting.md).

The apps, the web app and the server send no usage data or error reports to anyone.

## What's where

| Path                    | What                                                                    |
| ----------------------- | ----------------------------------------------------------------------- |
| `apple/`                | Native Mac and iPhone apps (Swift)                                      |
| `engine/`               | Engine shared by the Apple apps (Rust, UniFFI)                          |
| `core/`                 | Screen capture, remote control and calls on the Mac (Rust, `hopp_core`) |
| `backend/`              | API server (Go, Postgres, Redis)                                        |
| `web-app/`              | Web dashboard, and rooms in the browser (React)                         |
| `selfhost/`             | Docker Compose setup for the server                                     |
| `docs/`                 | Documentation site (Astro)                                              |
| `livekit-local-server/` | LiveKit for development                                                 |

[AGENTS.md](AGENTS.md) says how to build and test each part.

## License

[AGPL-3.0](LICENSE.md), like the original.
