# [SelfControl][website]

<p align="center">
    <img src="./.github/docs/screenshot.png" />
</p>

## About

SelfControl is a free and open-source application for macOS that lets you block **your own** access to distracting websites, your mail servers, or anything else on the Internet. Just set a period of time to block for, add sites to your blocklist, and click "Start Block". Until that timer expires, you will be unable to access those sites—even if you restart your computer or delete the application.

## This fork: scheduled blocks

This fork adds **recurring scheduled blocks** (e.g. weekdays 9:00–17:00, or every night 23:00–07:00).

- Schedules are stored and enforced by SelfControl's root daemon, so they start on time even when the app is closed, and survive reboots.
- Each schedule keeps its own copy of the sites to block (defaulting to your blocklist), so emptying your main blocklist can't weaken a schedule.
- If a block is already running when a schedule starts, the block is extended to the end of the schedule's window and the schedule's sites are added to it.
- A schedule can't be removed, turned off or shortened while it's active. You can still add sites to it.
- Less than 12 hours before a schedule starts, loosening it (removing, shortening, skipping that day) needs your admin password. Further out it doesn't.
- Schedule times are wall-clock times in your Mac's current time zone, so after travelling a 9:00 schedule runs at 9:00 local time. A running block always lasts as long as it was started for.
- If the Mac is asleep when a window starts, the block starts on wake. If the Mac is off, that window is skipped.

Manage schedules from **SelfControl → Schedules…** (⌘⇧S) or the **Schedules…** button, or from the command line:

```sh
selfcontrol-cli schedule list
selfcontrol-cli schedule add --name "Work" --days mon-fri --start 9:00 --end 17:00
selfcontrol-cli schedule add --days sun-thu --start 23:00 --end 7:00 --sites reddit.com,youtube.com
selfcontrol-cli schedule edit work --start 10:00
selfcontrol-cli schedule skip work --date fri
selfcontrol-cli schedule disable work
selfcontrol-cli schedule remove work
```

One-off blocks on any day: `selfcontrol-cli schedule add --date fri --windows 10:00-12:00,14:00-16:30` (`--date` takes today, tomorrow, a weekday or 2026-11-20; one-offs are deleted once over).

**Menu bar.** SelfControl puts an icon in the menu bar (a calendar, with a lock badge while a block is running). Click it for today's timeline: the running block and how long is left, a **Start Block** menu (25 minutes, 1 or 2 hours, or until a time; it becomes **Extend** while a block runs), and the day's scheduled blocks. **Week** (⌘2) widens it to the whole week; click a day's name to go back to that day. ← and → change the day, T jumps to today. Drag on the timeline to add a block (one-off or every week), drag a block to move it, drag its top or bottom edge to change its times; for a weekly schedule you choose "Only This Day" or "Every Week". A lock means the block is running or starts within 12 hours, so it can only be made longer. The panel never asks for your password to loosen anything: removing, turning off, skipping a day and other changes that need it are in the Schedules window: a list of weekly schedules and one-off blocks with an on/off switch each, **+** / **−**, and **⋯** (or right-click) for Edit…, Skip a Day and Turn Off. One-off blocks can be edited there too. SelfControl adds itself to your login items the first time it runs from Applications and starts in the menu bar at login; with the icon on, closing its last window leaves it running there with no Dock icon. Turn either off in Preferences → General. Blocks stay on the calendar once they're over: the daemon keeps a history of every scheduled window and every block that actually ran (started by hand or extended too) for about a year, in `/usr/local/etc/.org.eyebeam.SelfControl.history.plist`, so going back a day or a week shows what was blocked and when, even after a one-off is gone or a schedule has changed.

**Passwords.** The daemon decides, and the rule is the same for the app, the CLI and agents. No password is needed to:

- make blocking stricter with windows of at most 4 hours: start or extend a block, add sites, add or enable a schedule whose windows are 4 hours or less;
- loosen a schedule (remove, disable, shorten, move, skip a day) as long as everything it takes away is more than 12 hours away.

Everything else asks for an administrator password: loosening a schedule that's running or starts within 12 hours, or adding a longer restriction. The passwordless paths use separate authorization rights (`org.eyebeam.SelfControl.startShortBlock`, `tightenShortBlock`, `tightenSchedules`) that default to "allow"; set them to `authenticate-admin` with `security authorizationdb` to require the password again. The daemon stays loaded permanently, so it only needs (re)installing after an update: `selfcontrol-cli install-helper`.

**AI agents.** [`mcp/`](./mcp) has an MCP server so agents like Codex or Claude Code can start, plan, move and cancel focus blocks of a fixed site list, within the same rules: 4-hour windows, and nothing running or starting within 12 hours can be cancelled.

Other fork changes: builds with Xcode 27 / the macOS 27 SDK (deployment target macOS 13.0), Sparkle auto-updates are off (they would replace this build with upstream's), and Sentry crash reporting is removed. To build it yourself you need your own signing certificate: replace the team ID `ST2ZP3Y3L5` throughout the project, the Info.plists and `Daemon/SCDaemon.m`, then follow the build steps below (`git submodule update --init` first). The privileged helper only works when the app, CLI and daemon are all signed by the same team.

## Credits

Developed by [Charlie Stigler](http://charliestigler.com), [Steve Lambert](http://visitsteve.com), and [others](https://github.com/SelfControlApp/selfcontrol/graphs/contributors). Your contributions very welcome!

SelfControl is now available in 12 languages thanks to [the fine translators credited here](https://github.com/SelfControlApp/selfcontrol/wiki/Translation-Credits).

## License

SelfControl is free software under the GPL. See [this file](./COPYING) for more details.

## Building For Development

Users should always download the latest version of SelfControl from [our website][website]. If you want to contribute to SelfControl, you'll need to learn to build it for development. This can only be done on a Mac running a modern version of macOS.

1. Clone the SelfControl repo from GitHub.
2. Make sure you have a recent version of Xcode and the Xcode command-line tools installed.
3. Install [CocoaPods](https://cocoapods.org/): `sudo gem install cocoapods`
4. Install the SelfControl dependencies using CocoaPods: `pod install`
5. Open the `selfcontrol.xcworkspace` file (**NOT** `selfcontrol.xcodeproj`)
6. Build and run (you may need to update/remove code signing settings to make it build properly)

[website]: https://selfcontrolapp.com/
