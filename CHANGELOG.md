# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Output negotiation at every track start: Fonic requests the source sample
  rate, I/O buffer, and channel count, waits a bounded settle window on routes
  whose clock can follow the request (USB, HDMI, DisplayPort, line out), tries
  integer multiples within the same rate family, and reports the rate and
  channels the audio session actually settled on
- Per-stage quality grades (lossless, high, lossy) with their evidence in the
  signal path diagnostics, including the system mixer, volume, spatial audio,
  and Bluetooth codec stages
- Short fades on pause and resume, so the transport stops and starts on
  silence instead of a click
- Optional on-device loudness analysis (EBU R128), off by default; it runs
  only while the app is open, reads files locally, and sends nothing anywhere
- A Transitions setting (Off, Crossfade, Smart) that replaces the crossfade
  row; Smart overlaps each pair of tracks by its own fade-out and fade-in from
  loudness analysis and keeps consecutive album tracks gapless. Smart is not
  the default and still needs listening validation on real hardware
- An Output Sample Rate setting: Match Source, the default, asks the output
  for each track's own rate; Fixed holds it at one rate from 44.1 to 192 kHz,
  so a USB DAC need not re-lock between tracks, and the system resamples
  tracks at other rates. Changes apply from the next track
- Loudness analysis also measures each track's true peak (BS.1770-4) from the
  audio at its source rate
- An output over counter in the Signal Path: the Engine Output stage reports
  how many samples left Fonic above full scale during the current track, and
  the highest level. It counts only on the native engine while processing or
  monitoring is active; peaks between samples and processing after Fonic are
  not measured. Opening the Signal Path, or pulling to refresh, measures again
- The Signal Path lists what would clear each issue
- A Volume section in Audio Settings, which now holds the Replay Gain setting,
  with two new options, Raise Quiet Tracks and Headroom. Both are off by
  default, Reset to Defaults turns them off again, and both have been tested
  only in the simulator: how raised tracks, the limiter, and Headroom's blend
  sound still needs listening validation on real hardware
- Raise Quiet Tracks, shown while Replay Gain is on, lets Replay Gain turn
  tracks up as well as down. Only the native engine raises tracks, and only
  mono and stereo files, through a peak limiter: a track whose true peak has
  been measured by loudness analysis is raised only as far as that peak
  allows, and at most 12 dB; any other track is raised by at most 6 dB, and
  the limiter may soften its loudest peaks. The AudioKit engine only turns
  tracks down. The Signal Path lists the limiter as a processing stage, so a
  raised track does not grade eligible
- Turning Raise Quiet Tracks on or off while a track it raises is playing
  briefly fades the track out and back in as the limiter switches. A switch
  during a pause fade takes effect once the pause is silent, and one during a
  crossfade, an overlap, or the last 2 seconds before the next track starts
  can wait until a later pause, seek, or track, so it neither cancels the
  pause nor moves the next track's start
- Headroom plays audio 3 dB lower while Replay Gain, the equalizer, or a
  playback speed other than 1x changes it, to leave room for peaks between
  samples; tracks that nothing changes play at their own level. On the native
  engine, Headroom also blends crossfades and Smart overlaps so the two
  tracks together never rise above the louder one, where the usual
  equal-power blend can rise up to 3 dB above it when the tracks are alike.
  In exchange, the middle of a fade between unrelated tracks can be up to
  3 dB lower than with the equal-power blend. The AudioKit engine's linear
  crossfade is unchanged
- A Favorites list, opened from the Library's More menu or the row above your
  playlists, an Add to Favorites or Remove from Favorites item in every track
  menu, and a Home Favorites card built from the tracks you have hearted
- Rename and delete for playlists, from a playlist's context menu or swipe
  actions in the Library and from Playlist Options on the playlist's page;
  deleting asks for confirmation first
- Remove from Library, behind a confirmation: the track leaves the library,
  its playlists, and the queue, and if Fonic keeps its own copy of the file,
  that copy is deleted; files stored elsewhere stay where they are. Removing
  the playing track moves playback to the next track in the queue
- One track actions menu wherever a track is listed (Library, Search, Home,
  album, artist, and genre pages, and Favorites): Play Next, Add to Queue,
  Add to Playlist, the favorite toggle, Track Info, and Remove from Library
- A brief confirmation when Play Next or Add to Queue changes the queue, with
  a VoiceOver announcement and a haptic that follows the Haptic Feedback
  setting
- Files without tags take their title from the file name and, when imported
  in a folder, their artist, album, disc, and track number from the folder
  names and the file name. Names taken from folders stay on the device and
  are never sent to metadata lookups

### Changed

- Bit-perfect eligibility follows the gain and crossfade actually applied
  rather than settings flags, and the diagnostics list one stage per active
  cause: ReplayGain at 0 dB or a configured but idle crossfade no longer marks
  a track ineligible
- In Track mode, ReplayGain falls back to a loudness-derived gain for untagged
  tracks that have been analyzed
- The time-pitch stage is bypassed at 1.0x playback speed
- The library store moves to schema version 5, which adds a table for
  loudness analysis results
- Crossfade and Smart transitions overlap tracks whether or not Gapless
  Playback is on; the Gapless toggle now controls only transitions with no
  overlap and AudioKit's preloaded fallback
- On the native engine, an overlap is shortened to at most half the incoming
  track's length, so a short next track still plays to its end
- A Stop command from the system's remote controls, such as an accessory,
  keeps the current track and its position, so Play resumes where it
  stopped; Fonic's own stops are unchanged
- Albums and artists are deleted when their last track leaves the library,
  and a one-time sweep removes the ones that are already empty
- Wired headphones are graded at a conservative 16-bit output whatever their
  adapter is called, because iOS does not report the output bit depth, so a
  24-bit source there no longer grades eligible. Only wired headphones, line
  out, USB, and Thunderbolt routes can grade eligible: Bluetooth reports its
  codec, and the built-in speaker, AirPlay, CarPlay, HDMI, and unknown or
  empty routes are graded unverified
- Loudness analysis keeps its 100 ms steps on the exact sample clock, and
  analyses stored by earlier builds are recomputed once, the next time
  Loudness Analysis runs
- Widget artwork is stored at 360 pixels; thumbnails saved by earlier builds
  are discarded and saved again as each track plays
- The equalizer's automatic preamp is sized from the combined response of all
  bands at the sample rate being played, rather than from the largest single
  boost, which let neighboring boosts add up above full scale
- The Lossless and Hi-Res Lossless badges describe playback only when the
  current track's signal path grades lossless with the output measured at
  the source rate; otherwise they read Lossless Source or Hi-Res Lossless
  Source
- The signal path is measured again after equalizer, speed, ReplayGain,
  transition, volume, and route changes, including an output lost while
  paused
- Tapping a track plays the list it is shown in from that track (the whole
  Library list in its current sort, an album, an artist, search results, or
  a genre) instead of adding the one track to the old queue
- In a search of several words, each word must appear in some field of the
  track, album, artist, or playlist, so "artist title" finds the track
- The Library keeps each section's sort choice across launches
- Skip Next from Shortcuts and the widget's Next button act only when there
  is a track to skip to, and Next at the end of the queue releases audio to
  other apps
- The widget's Previous button stays enabled whenever a track is shown and
  restarts the track when there is nothing before it
- The sleep timer can start before anything has played, and a timer that
  runs out while nothing is playing ends without pausing or fading
- Requests to TheAudioDB, MusicBrainz, and the Cover Art Archive, and artwork
  downloads from every source, are not made over a Low Data Mode connection,
  and responses are read with a size limit
- Renamed for clarity: the Audio Settings row (was Audio Engine), Reset App
  Preferences (was Reset All Settings, which never reset audio settings), and
  the File Manager's Copy Files Here (was Import Files)

### Fixed

These fixes were tested in the simulator. Routes, interruptions, Bluetooth,
AirPlay, USB DACs, background audio, and audible transitions still need
validation on real hardware.

#### Playback

- On the native engine, Crossfade and Smart's fallback crossfade overlap the
  end of the outgoing track on automatic advance, instead of fading the next
  track in after the first one ended
- With Gapless off, album tracks that Smart would join start normally
  instead of fading in from silence
- The native engine keeps the playback position across route changes, and a
  crossfade interrupted by a route change is cancelled instead of stalling
- Seeking to the end of a track finishes it instead of replaying it, and a
  drag to the far end of the scrubber plays the last moment
- Pause, seek, and Stop during an automatic advance act on the new track
  instead of leaving the player, queue, and position on the finished one
- The end of a track no longer cancels a track you chose while it loads
- Changing the playback speed prepares the next track again at the new rate
- A crossfade into a track at another sample rate or channel count
  negotiates the output first
- A change of audio engine during playback takes effect at the next track
- A failed audio engine recovery pauses at the current position with a
  message, and Play resumes from there
- A track whose format the native audio graph rejects is skipped as a track
  failure, while an engine that cannot start is retried
- Pause and Stop silence playback before the queue is saved, and the
  playback error banner clears after the next successful start
- A-B loop points are taken at the engine's position
- On AudioKit, a seek or crossfade during a pause fade restores the full
  level
- On the native engine, changing Replay Gain or the playback speed while a
  Crossfade or Smart overlap plays into the next track no longer brings the
  outgoing track back to its unfaded level, which could push loud material
  past full scale; the overlap applies the change at its next step

#### Queue

- A track queued twice is handled as two entries for selection, removal,
  shuffle, and repeat
- Queued tracks keep their sample rate, bit depth, and favorite. A queue
  saved by an earlier build shows 44.1 kHz and 16-bit until its tracks are
  queued again
- Play Next or Add to Queue with nothing selected shows the first queued
  track, paused
- Queue changes made while the saved queue loads at launch are kept and
  added after it
- Short tracks played to the end count as plays, and listened time follows
  the playback speed
- A row tapped in the queue sheet shows its playback error inside the sheet

#### Library

- Imports join an existing artist or album whatever the case or accents, so
  one name spelled with and without accents no longer splits in two; rows
  already split are not merged
- Artist pages list every track and album counted for the artist, and album
  tracks without numbers are ordered by file name
- The Library, album and artist pages, and the File Manager keep their items
  and scroll position while they refresh, and a page opened during a refresh
  stays open
- A Library section whose first page failed to load shows that it is loading
  while it tries again, after Try Again or when you return to it, instead of
  an empty section or the empty library's offer to import music
- Returning to the Library shows current play counts, favorites, and
  playlist changes
- Loudness analysis continues past files it cannot read
- Recovery mode says that the library could not be opened and why Import and
  New Playlist are off, and an audio startup failure shows its own message
  with Try Again instead of a permanent Limited Mode banner

#### Import and metadata

- Imports read embedded lyrics, MP3 and FLAC track and disc numbers, and MP3
  ReplayGain tags, and fill in genre, year, composer, conductor, and comment
  for formats that did not supply them. Tracks already in the library are
  filled in from their imported files, without replacing values they have
- Files without a title tag are no longer named after an internal staging
  file; a one-time repair renames the tracks affected
- Cancel stops a large file copy promptly and leaves no partial file, and
  copies keep the source file's dates
- Each file that fails to import shows one reason in plain language
- WAV files whose header leaves the size unset, as streaming encoders write
  them, import and play
- The tag backfill retries files it could not read on later launches, up to
  three passes, instead of marking itself complete
- Import progress counts files as they are found and always shows the final
  count
- Metadata lookups keep finished results when a run is interrupted, treat
  artwork a provider does not have as unavailable rather than failed, keep
  review suggestions and list them first, and are not repeated for every
  album after the tag backfill fills in track numbers

#### Home, Search, and Now Playing

- Home refreshes after imports and other library changes, and the For You
  card re-reads its tracks and is generated only while Home is on screen
- The genre sheet keeps paging, refreshes in place after library changes,
  and localizes its sort names
- Search keeps its results while you type, records a recent search for the
  query that produced the result you opened, shows a single search field,
  and takes taps across the whole album, artist, or playlist row
- Artists opened from Home and Search play their tracks in context
- Lyrics, Track Info, and the favorite heart follow the track on screen, and
  a favorite change reaches the queue, Home, and the Library
- The scrubber stays usable while a track loads or seeks and is disabled
  when nothing is loaded
- Opening the Equalizer no longer turns a disabled preset back on, and a
  failed equalizer change shows Try Again
- The sleep timer says why a preset did not start it
- The eligibility symbol beside the quality badge shows only for the track on
  screen

#### Signal Path

- Measured output rate and channels take precedence over the route's
  estimated capabilities, and USB routes list 88.2 and 176.4 kHz
- A measurement is shown only for the track it was taken on
- Problem stages are marked with a symbol and text, not color alone, and an
  expanded stage reads its evidence to VoiceOver
- The processing label follows Fonic's own processing and the measured
  engine state, and volume is listed once
- The unverified banner says why the verdict is unverified, and stage and
  health-event text is localized

#### Widgets

- Widgets show playback as ended shortly after the projected end of the
  track, and the app publishes a paused state when it quits
- At launch, widgets keep their previous state until playback is restored,
  then show the saved position
- Widget controls have VoiceOver labels and larger hit areas, and shuffle and
  repeat no longer show their state by color alone. The Large widget's
  buttons are wider but still under 44 points
- Widget artwork refreshes when it changes, thumbnails of removed tracks are
  pruned, and the least recently shown thumbnails are evicted first
- Widget progress advances at the right pace at speeds other than 1x
- Widget links open the Library, and open Now Playing only over a current
  track

#### Accessibility

- Home cards and artist images scale with Dynamic Type, and capped widths
  keep them inside their shelf
- Track rows say which track is playing or paused and speak its duration,
  and their info buttons take taps across their full frame
- VoiceOver reads A-B loop points on the progress slider and no longer
  reaches the hidden artwork button behind lyrics

## [1.0.0-alpha.1] - 2026-09-27

First public pre-release. Fonic HiFi targets iOS 27 and Xcode 27 and is
distributed as source only; there is no App Store or TestFlight build. Expect
breaking changes before 1.0.0. The public repository starts from a fresh
history; earlier development history is not included.

### Added

- Multi-engine audio playback (AVAudioEngine and AudioKit) for supported
  ALAC, FLAC, WAV, AIFF, MP3, and AAC inputs
- Track-transition and high-resolution playback paths requiring real-device
  verification; no measured gapless or bit-perfect guarantee
- Local-only SwiftData library with folder import, metadata extraction, and
  artwork handling
- SwiftUI interface with iOS 27 Liquid Glass design, artwork-reactive
  theming, a System/Light/Dark appearance setting, and accessibility support
- Grounded on-device Home recommendations via Foundation Models, using bounded
  local candidate metadata, validated request-local tokens, and an immediate
  local fallback; Surprise Me remains entirely local
- Home Screen and Lock Screen widgets
- 10-band equalizer with DSP processing
- Optional online metadata and artwork enrichment through TheAudioDB,
  MusicBrainz/Cover Art Archive, and Apple Music, disabled by default

### Changed

Since the initial public source commit:

- The native AVAudioEngine path is the default engine and now decodes FLAC,
  so FLAC gets native gapless scheduling and EQ; AudioKit remains an explicit
  choice or availability fallback.
- Playback stays in context with the mini player instead of opening Now
  Playing, and lyrics show in the artwork area.
- Library, Home, Now Playing, and Settings received UI/UX and Liquid Glass
  refinements, including contrast-safe artwork accents and a non-blocking
  import status.
- The audio render tap is installed only while runtime monitoring is active.

### Fixed

- Playback recovers from failed starts, and a failed start keeps the previous
  track playing.
- Shuffle order stays stable across queue edits, and collections start with
  consistent shuffle behavior.
- Widgets show live progress without using up WidgetKit's reload budget.
- Playback App Intents work when the system launches the app in the
  background.
- Imports keep waiting for iCloud downloads that are still progressing.
- Equalizer drags start on the slider thumb, so swipes elsewhere scroll the
  list.
- Connecting Apple Music completes after the system permission prompt.

[Unreleased]: https://github.com/keiranhaax/fonic-hifi/compare/v1.0.0-alpha.1...HEAD
[1.0.0-alpha.1]: https://github.com/keiranhaax/fonic-hifi/releases/tag/v1.0.0-alpha.1
