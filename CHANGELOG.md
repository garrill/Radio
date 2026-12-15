# Changelog

All notable changes to Radio are recorded here. The section under `## [X.Y.Z]` for a
release is what `scripts/sign_and_update_appcast.sh` embeds as that build's Sparkle
release notes, so keep entries user-facing.

## [0.6.0]

### Live audio equaliser

- The equaliser is now affected by the actual stream audio 
- See easily if NTS is transmitting silence so you can jump in the chat with your John Cage jokes 
- Adjusted the design of the equaliser to sit on whole pixels
- Fixed a bug that crashed the app when bad data is sent down the stream.

## [0.5.1]

### MacOS 27 fixes & UX tweaks

- Menu bar icon correctly toggles opening and closing app
- 'Up next' item links to channel timetable
- Volume control section enabled by default 
- Mixtape parent toggle pinned to top of window
- Fixed visual glitch when mixtape tooltips active

## [0.5.0]

### Widgets & Customisation

- Now playing / up next widgets for MacOS desktop
- Added optional volume control to bottom menu
- Added optional schedule link to bottom menu 
- Settings to enable / disable bottom menu items
- Settings to hide progress bar and up next
- Tooltip on current Infinite Mixtape displaying show name

## [0.4.0]

### Infinite Mixtapes

- Added new Settings pane with toggle for Infinite Mixtapes
- Picker to show the mixtapes you want to see
- Auto layout of mixtapes in window
- Debug option in Settings to export logs
- Option to clear cache so you can log out of Tracklist window
- Fixed channel row being too wide if there was a long location name

## [0.3.0]

### Optimisations

- Opens in background at login
- Resized images better so they aren't crispy on 1× screens
- Respect system time format (12/24hr)
- Changed now playing animation to use less CPU
- Fixed Settings tab bar being squashed

## [0.2.0]

### Beta polish

- Option to open at login
- Show better errors
- Added messaging and disclaimers
- Performance optimisations
- UI tweaks

## [0.1.0]

### First beta.

- Menu-bar app streaming NTS 1 and NTS 2 with now-playing / up-next info
- Live tracklist window per channel
- Now Playing and media-key integration
- Adjustable artwork size, optional tracklisting link, configurable chatroom link
