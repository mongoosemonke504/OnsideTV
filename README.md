<p align="center">
  <img src="docs/icon.png" width="128" alt="Onside TV app icon">
</p>

<h1 align="center">Onside TV</h1>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-26%2B-black?logo=apple" alt="iOS 26+">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/mongoosemonke504/OnsideTV" alt="MIT License"></a>
  <a href="https://github.com/mongoosemonke504/OnsideTV/releases/latest"><img src="https://img.shields.io/github/v/release/mongoosemonke504/OnsideTV?label=release" alt="Latest release"></a>
  <a href="https://discord.gg/msq2tcd5Rg"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&logoColor=white" alt="Discord"></a>
</p>

<p align="center">
  <a href="https://github.com/user-attachments/assets/98faa81e-5d7b-449d-8f68-e64800c212b2"><img src="docs/demo.gif" width="300" alt="Onside TV demo: tap a game and it finds the channel"></a>
  <br>
  <sub><a href="https://github.com/user-attachments/assets/98faa81e-5d7b-449d-8f68-e64800c212b2">Watch the full video with sound</a></sub>
</p>

Live sports scores and a TV player in one iPhone app. It used to be called Nebulo, same app with a new name.

Check the scores, tap a game, and it finds the channel that's showing it on your own TV service.

Heads up: Onside TV doesn't come with any channels. You sign in with the M3U or Xtream login from your own TV provider.

## Screenshots

| Home | Sports | Watching |
| :---: | :---: | :---: |
| <img src="docs/screenshots/home.gif" width="240" alt="Home screen"> | <img src="docs/screenshots/sports.gif" width="240" alt="Game card with stats and lineups"> | <img src="docs/screenshots/watching.gif" width="240" alt="TV guide and watching a channel"> |

| Search | Multi-View |
| :---: | :---: |
| <img src="docs/screenshots/search.gif" width="240" alt="Search"> | <img src="docs/screenshots/multiview.jpg" width="240" alt="Multi-View with four streams"> |


## Installation

Onside TV isn't on the App Store, so you install it yourself with [SideStore](https://sidestore.io). It's free and works with a normal Apple ID.

1. Set up SideStore on your iPhone by following their [install guide](https://docs.sidestore.io/docs/installation/prerequisites). You need a computer for this part, but only once.
2. On your iPhone, open the [latest release](https://github.com/mongoosemonke504/OnsideTV/releases/latest) and download the `.ipa` file.
3. Open SideStore, go to **My Apps**, tap **+** and pick the file you just downloaded.
4. Open Onside TV and sign in with your provider's M3U or Xtream login.

With a free Apple ID, apps installed this way have to be refreshed every 7 days. Open SideStore and tap **Refresh All**, or let it do it in the background.

[AltStore](https://altstore.io) works too if you already use it. Steps 2 to 4 are the same.

**Get updates inside SideStore:** in SideStore, open **Sources**, tap **+** and add this URL:

```
https://mongoosemonke504.github.io/OnsideTV/source.json
```

Onside TV then shows up in SideStore's Browse tab, and new versions appear under **My Apps** when they come out. You can also update by hand: download the new `.ipa` and install it the same way. Your channels and settings stay.

Releases from before the name change were called Nebulo. Same app.

## Features

### Sports
- Live scores, schedules and standings for the NFL, college football, NBA, WNBA, college basketball, MLB, NHL, soccer from all over, F1, golf, tennis, MMA and more
- Favorite your teams, leagues, drivers and golfers so their next game or live score shows up on the home screen
- Team, league and driver pages with schedules, results, standings, rosters and stats
- Game cards with lineups, team stats, momentum, shot maps and box scores
- Live Activities so you can follow the score from your Lock Screen and Dynamic Island
- Reminders before a game starts

### Finding the game
When you tap a game, the app looks through your channels for it. It matches both team names against your TV guide around the start time. If it's sure it found the right channel it just starts playing, and if not it shows you the best matches to pick from.

### Watching
- TV guide with what's on now and next, plus the full schedule for each channel
- Multi-view to watch up to 4 streams at once
- Picture in Picture and AirPlay, and the audio keeps playing when you leave the app
- Record shows from the guide or set your own time
- Catch-up if your provider supports it
- Swipe up for a quick channel switcher, or swipe left and right to change channels
- Subtitles, closed captions, audio tracks and aspect ratio options

### Playlists
- Xtream Codes logins and M3U playlists, and you can use more than one at a time
- Add extra XMLTV guide links
- Search channels, shows and teams
- Rename, hide and reorder channels

### Look and feel
Made for iOS 26 with Liquid Glass all through the app.

## Requirements
- An iPhone on iOS 26 or newer
- Your own TV provider's M3U or Xtream login

## Privacy
No accounts, no ads, no analytics and no tracking. Your login stays on your phone and only gets sent to your provider.

## ❤️ Support the project

Onside TV is free and open-source. If you enjoy using it, consider supporting it on Ko-fi!

<a href="https://ko-fi.com/mongoosemonke">
  <img src="https://ko-fi.com/img/githubbutton_sm.svg" alt="Support me on Ko-fi">
</a>

Come hang out in the [Discord](https://discord.gg/msq2tcd5Rg) too.

## Contributing

Help is welcome, whether it's code, bug reports or ideas.

- **Report a bug or ask for a feature:** [open an issue](https://github.com/mongoosemonke504/OnsideTV/issues/new). Say which iPhone and iOS version you're on, and what you were doing when it went wrong.
- **Fix something:** issues marked [good first issue](https://github.com/mongoosemonke504/OnsideTV/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22) are a good place to start. Fork the repo, open `OnsideTV.xcodeproj` in Xcode 26, make your change and open a pull request. Keep each pull request to one fix or feature.
- **Talk it through first:** for anything big, ask in the [Discord](https://discord.gg/msq2tcd5Rg) before you start so you don't do work that clashes with something already planned.

## License

The code is under the [MIT License](LICENSE). That doesn't cover the Onside TV name or the app icon, so if you publish your own version, please give it a different name and icon.

Video playback uses [VLCKit](https://code.videolan.org/videolan/VLCKit), which has its own license ([LGPL-2.1](https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html)).

---

*Found a bug? [Open an issue!](https://github.com/mongoosemonke504/OnsideTV/issues)*
