# Easy Codex Switcher (No EXE)

A single-file, zero-dependency Windows account switcher for the **Codex Desktop App**. Written in pure readable PowerShell/Batch—no compiled `.exe` binaries, no external runtimes, and no plaintext credentials saved on disk.

## Features
* **100% Auditable Single File:** Everything lives in `CodexSwitcher.bat` so you can read every line before running it.
* **DPAPI Encrypted Storage:** Saved accounts are encrypted locally to your Windows user profile in `%USERPROFILE%\.codex-switcher\*.dpapi`.
* **Docked Directly to Codex Desktop:** Attaches a compact pill to the bottom-left of your Codex window showing your active account and live **5-hour** and **weekly** usage limits.
* **Silent & Headless:** Runs in the background with no leftover PowerShell/console window and auto-attaches whenever you open Codex.
* **Auto-Detects New Logins:** Click **+ Add Account**, sign in to Codex Desktop, and the switcher automatically catches and saves the new profile.

## Quick Start
1. Download **`CodexSwitcher.bat`** from the [Releases](../../releases) page (or open `CodexSwitcher.bat` above and click the **Download raw file** button).
2. Double-click **`CodexSwitcher.bat`**.
3. Open **Codex Desktop**—the switcher bar will appear at the bottom-left of the window.
4. Click the bar to save your current login, add another account, rename/delete profiles, or switch in one click.

*(Tip: Drag the bottom bar to adjust its position, or right-click it for quick actions.)*

## How It Works
* Configures `cli_auth_credentials_store = "file"` in `%USERPROFILE%\.codex\config.toml`.
* Closes Codex Desktop, saves any refreshed token from the active account, atomically swaps `%USERPROFILE%\.codex\auth.json`, and relaunches Codex.
* Queries your local account's usage limits directly from your machine—no proxies, telemetry, or third-party servers.
