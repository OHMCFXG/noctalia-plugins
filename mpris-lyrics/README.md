# MPRIS Lyrics

Synced lyrics on the Noctalia bar for whatever MPRIS player is playing.

- Lyrics from NetEase Music, QQ Music, or LRCLib, with automatic fallback.
- Word-by-word highlight when the source has word timing (some NetEase and QQ
  Music songs).
- Optional second line with the translation or romanization.
- Stays in sync on seeks, skips, and pauses, and ignores browser tabs by default.

| Field | Value |
| --- | --- |
| ID | `0x1ce/mpris-lyrics` |
| Entries | bar widget `bar`, service `lyrics` |

## Requirements

- Noctalia v5.5.0 or newer (`plugin_api = 51`)
- `busctl` (systemd) to read the player's playback position
- `openssl` for NetEase search. QQ Music word timing also uses `openssl zlib`;
  when your openssl build lacks it, QQ Music still works without the highlight.
- Network access to NetEase, QQ Music, and LRCLib

## Install

```sh
noctalia msg plugins source add personal git https://github.com/OHMCFXG/noctalia-plugins.git
noctalia msg plugins enable 0x1ce/mpris-lyrics
```

Then add `0x1ce/mpris-lyrics:bar` to a bar in the bar editor and play something.

| Input | Action |
| --- | --- |
| Hover | Title, artist, player, state, and lyrics source |
| Right-click | Fetch the lyrics again |
| Middle-click | Widget settings |

## Settings

**Settings → Plugins → gear** (shared by all bar instances):

| Setting | Key | Default | Notes |
| --- | --- | --- | --- |
| Player Filter | `playerFilterMode` | ignore listed | `off` / `blacklist` / `whitelist` |
| Filter List | `playerFilterList` | firefox, chrome, zen | Partial, case-insensitive match on player name or app ID |
| Preferred Lyrics Source | `primaryLyricsSource` | NetEase | Others are tried if it has no lyrics |
| Prefer Player Lyrics | `preferPlayerLyrics` | off | Use lyrics the player itself provides |
| Lyrics Offset | `lyricAdvanceMs` | 0 | ms; positive shows lyrics earlier |
| NetEase Encryption Timeout | `requestTimeoutMs` | 5000 | Advanced; rarely needs changing |

**Middle-click the widget** (per bar instance):

| Setting | Key | Default | Notes |
| --- | --- | --- | --- |
| Width Mode | `barWidthMode` | adaptive | Fixed mode ends long lines with an ellipsis |
| Fixed Width | `barMaxWidth` | 180 | px; only in fixed mode |
| Alignment | `textAlign` | center | Applies with fixed width or two lines |
| Hide When Idle | `barHideWhenIdle` | on | |
| Status Dot | `showBarStatusDot` | on | Color shows searching / ready / error |
| Left / Right Padding | `paddingLeft` / `paddingRight` | 3 | px |
| Word Highlight | `lyricFill` | on | Only for lyrics with word timing |
| Show Second Line | `showSecondaryLine` | off | Translation or romanization |
| Second Line Content | `secondaryLineContent` | translation | |
| Lyric / Second Line Font Size | `secondaryPrimaryFontSize` / `secondaryFontSize` | 12 / 10 | Advanced, two-line mode |
| Line Spacing | `secondaryLineGap` | -4 | Advanced; negative tightens the lines |
| Second Line Opacity | `secondaryOpacity` | 70 | Advanced; 30–100 |

## How it works

- **Track** comes from `noctalia.mediaPlayer()`. **Position** comes from the
  player's own MPRIS `Position` via `busctl` (every 400 ms while playing, 1 s
  while paused) and is interpolated locally in between. Noctalia's own position
  can stay offset by minutes for some players, so it is only a cold-start guess.
- **Jumps** over 1.5 s (seek, new track) are applied once a second sample agrees,
  so one bad sample never moves the lyrics.
- **Paused players**: when the shell hands the active player to a filtered one
  (pausing a music app often hands it to a browser tab), the plugin keeps
  following the last allowed player until it exits or another allowed player
  starts.
- **Word timing**: NetEase `yrc` is a plain GET (`/api/song/lyric/v1?yv=-1`). QQ
  Music `QRC` is decrypted in Luau (QQ's non-standard 3DES, spread across ticks,
  about 100 ms CPU per song) and inflated with `openssl zlib -d`. Any failure
  falls back to plain LRC. The widget only ticks fast (66 ms) while a
  word-timed line is playing.

## Troubleshooting

- **No lyrics, bar hidden**: check the player is not matched by the filter list.
- **Lyrics consistently early or late**: adjust Lyrics Offset.
- **Logs**: `grep mpris-lyrics ~/.cache/noctalia/noctalia.log`. Each fetched
  track logs its title and source.
- Manifest or translation changes need the plugin disabled and enabled again;
  `.luau` edits hot-reload.

IPC refresh:

```sh
noctalia msg plugin 0x1ce/mpris-lyrics:lyrics all refresh
```

## Files

| File | Role |
| --- | --- |
| `service.luau` | Player tracking, playhead, fetch orchestration, snapshot |
| `widget.luau` | Bar rendering from the snapshot |
| `lib/text.luau` | Text normalization, track keys, search scoring |
| `lib/lrc.luau` | Sliced LRC / word-timed parsers, line lookup, translation merge |
| `lib/player_meta.luau` | Lyrics embedded in player metadata |
| `lib/qrc.luau`, `lib/qrc_tables.luau` | QQ Music QRC decryption (algorithm from [WXRIW/QQMusicDecoder](https://github.com/WXRIW/QQMusicDecoder), MIT) |
| `sources/*.luau` | NetEase, QQ Music, LRCLib fetchers and HTTP helpers |
| `translations/*.json` | English (fallback) and Simplified Chinese |
