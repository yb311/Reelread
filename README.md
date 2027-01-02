# Reelread

A native Mac app that turns any video or recording into illustrated notes, subtitles and a
library where every spoken word and every picture can be searched. It works with Gemini, OpenAI,
Ollama, LM Studio and others, or with models that run on the Mac itself.

Download [Reelread.dmg](https://github.com/yb311/Reelread/releases/latest/download/Reelread.dmg), open it and drag Reelread to the
Applications folder. It needs macOS 15 and Apple silicon, and keeps itself up to date.

## Build

Needs Xcode 26, macOS 15 or later and a Mac with Apple silicon; Macs with Intel are not supported.
Xcode fetches one package, [argmax-oss-swift](https://github.com/argmaxinc/argmax-oss-swift) (WhisperKit
and SpeakerKit). Two programs are kept ready built in `Tools`: `ffmpeg` (`Scripts/build-ffmpeg.sh`) and
`llama-server` (`Scripts/build-engines.sh`).

```bash
open OmniVideo.xcodeproj
```

Run the tests:

```bash
xcodebuild -project OmniVideo.xcodeproj -scheme OmniVideo -derivedDataPath build test
```

All of them take about six minutes. GitHub leaves out the three that work through hours of video (`testALong…`), so run
these on your own Mac before pushing changes to the processing.

Build a release:

```bash
xcodebuild -project OmniVideo.xcodeproj -scheme OmniVideo -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build/release build
```

## Releases and updates

Every push to `main` that changes the app makes a release (`.github/workflows/release.yml`): GitHub tests it, builds it,
signs it, has Apple check it and publishes it as version 0.1.<number of the run> under
[Releases](https://github.com/yb311/Reelread/releases).
Copies in use look there every six hours (`Support/Updater.swift`, with [Sparkle](https://sparkle-project.org)), fetch a new
version quietly and change to it when they quit. They only accept what is signed with the update key.

The keys are set up once, in Terminal, with `Scripts/setup-release.sh`. Run it again when the certificate has expired
or a password has changed. Until then, a push is only tested. `Scripts/release.sh` also builds by hand; copies
built straight from Xcode have no update key and never update themselves.

`LiveTests` export a copy of a real library, or have its notes written again by the real model, which
costs money. They only run when `TEST_RUNNER_OMNI_COPY` (and `TEST_RUNNER_OMNI_REDO=1`) is set.
`testOnThisMac` works through a recording with the models on this Mac, which is free but takes minutes;
it needs `TEST_RUNNER_OMNI_MODELS`, `TEST_RUNNER_OMNI_MEDIA` and `TEST_RUNNER_OMNI_OUT`.

After changing interface text, run `python3 Scripts/check-translations.py`. Interface text is
written in Chinese in the code, with English and Spanish in `Support/Translations.swift`.

## Who does the work

Notes, questions, translation and subtitles are chosen one by one (`Job`, `ModelChoice` in
`Processing/Services.swift`), each with any source and model that can do it:

| | Notes, stills, diagrams | Questions, translation | Subtitles | Watching the video |
| --- | --- | --- | --- | --- |
| Gemini | yes | yes | yes, with speakers | yes |
| OpenAI | yes | yes | words only | no |
| This Mac | from 16 GB of memory | from 16 GB of memory | yes, with speakers | no |
| Ollama | models with room for 12,000 tokens | from 7,000 tokens | words only, models that hear | no |
| LM Studio, llama.cpp, Jan and others | the same | the same | no | no |

Drawing and rewriting go with the notes. If the choice for subtitles has no key, this Mac makes them.
The guide at the first start (`Views/AISetup.swift`) sets all four at once.
All writers are behind the protocol `AIClient`; `AILimits` says how much each can take in at once, and
the queue divides the work accordingly.

- `GeminiClient` and `OpenAIClient` (Responses API) start jobs that go on while the app is closed.
- `ChatClient` speaks the Chat Completions format, and Ollama's own, because that is the only one in which
  Ollama can be told how much to take in. By default it may take only 4,096 tokens and drop the rest silently.
  Everything goes in one message with `[img]` where the pictures belong; split into many, small models lose the thread.
  LM Studio needs `reasoning_effort: none`, or its models think for many times as long as they write.
- Small models may go on with empty sections until they are cut off. `StrictSchema.bounded` and
  `Prompts.notesSchema(sections:)` put an end to every list for Ollama, LM Studio, llama.cpp and this Mac.
- `Connections` looks for programs at their usual addresses (`Service.known`) while the settings or the
  guide are open. Ollama, LM Studio and llama.cpp say what their models can do; the models of all other
  services are asked a few tiny questions when they are chosen (`ChatClient.probe`).
- `LMStudioLoader` has LM Studio load a model with enough room, and unloads it five minutes after it was
  last needed and when the app quits. Models the user loaded are left alone.
- `SpeechClient` has words written down elsewhere, in phrases cut at pauses. No current model of OpenAI
  says when something was said. If the subtitle model of this Mac is there, it listens too and the words
  are matched with what it heard, which gives times and speakers (`Subtitles.timed`). Otherwise the time
  of a phrase is shared out over its sound, and everyone is one speaker.
- `SpeechEngine` runs Whisper large-v3 turbo and tells speakers apart, inside the app, on the Neural Engine.
- `WritingEngine` runs a Gemma 4 model with `llama-server`, a program of its own that only this Mac can reach. It
  quits five minutes after it was last needed, and whenever the app does.

Which model this Mac runs by itself follows from the memory (`Machine.writer`): E4B from 16 GB, 12B
from 24 GB, 26B from 32 GB. `ModelStore` downloads it from Hugging Face or a mirror, continues where it stopped, and
accepts only files with the checksum in `ModelFiles.swift`, which `Scripts/list-models.py` writes. Those who want another model use Ollama or LM Studio.

## How a video is processed

1. **Text in the picture, on the Mac.** `ScreenReader` checks the picture twice a second (once a
   second in videos over 40 minutes, every two seconds over 3 hours) and reads it with Apple's
   Vision framework whenever it has changed. Every line is kept with the time it appears and
   disappears. This costs nothing and needs no API key. The same pass keeps small samples of the
   picture for step 3, so the video is decoded only once.
2. **Subtitles.** The sound is cut into pieces of about 20 minutes at quiet moments and
   transcribed by whoever was chosen for subtitles. Lines too long for one subtitle are split on the Mac.
3. **Stills, on the Mac.** They come last because by then it is known what is written and said.
   Every state of the picture, every new line of text that is not a subtitle, and every moment
   the speaker points at the picture is a stretch of time that a still has to touch.
   `SceneDetector` takes the fewest moments that touch them all, each as late as possible, when a
   slide is complete, and avoids transitions. When there are too many (one for every
   4 seconds, at most 240, more for videos over 100 minutes), those without new text go first.
4. **Notes.** For each part, `StillSelector` ranks the stills and shows up to 180 side by side to
   the model that also writes the notes. Reading the transcript along, it picks at most 60 that
   help to understand something. Only these are sent in full, small print in the highest
   resolution, with the transcript and the text from step 1. If picking fails, the ranking counts.
   The model then says what kind of recording it is (general, lecture, tutorial or conversation). For each
   section it first notes the aim and the facts it rests on. A section makes one point and has at
   most one thing that shows it: a picture beside the text, a row of pictures, a table, a quote, a box. The app turns them into Markdown
   that can be edited (`ModelOutput.compose`, `NoteBlocks.swift`), draws and exports it. The model also names what
   holds the recording together. Only a course of events, causes, a contrast or amounts get a diagram (timeline, flow,
   comparison, bars); a tour or separate insights get takeaways instead. Diagrams come back as
   data and are drawn by the app, so they can be edited and exported. Overview, takeaways and the main
   diagram are written after the sections, from the same facts. `PDFText` corrects the
   PDFs macOS makes, whose Chinese could otherwise not be searched or copied.
5. **Translation.** Off unless asked for. Subtitles are translated line by line.
6. **Watching the video.** Off by default. The whole video can be watched for every import (in the
   settings), for single files while importing, or later, also just a part. The transcript, text
   and chosen stills are sent along with it. A copy of at most
   720p with few pictures a second is uploaded, without sound if there is a transcript. Gemini
   looks at it 4 times a second up to 2 minutes, 2 up to 10 minutes, once up to an hour, and finds
   its own way through anything longer. A part adds sections to the notes; the whole video writes
   them again.

The numbers above are for Gemini; others get fewer stills, less text and shorter parts, see `AILimits`.

Recordings over an hour and a half are divided into parts of about an hour, cut at a pause. Notes
are written part by part, each with its own stills, and then brought together under one overview
and diagram. Listening without subtitles and watching closely work the same way, because Gemini
takes at most 9.5 hours of sound and files of 2 GB at once. There is no fixed limit on length.

Small models (this Mac, Ollama, LM Studio and the like) lose the thread in so much at once. They first only
divide a part into sections (`Prompts.outline`), and then write one section after the other from nothing but
its own stretch of words, screen text and stills (`Processor.writeSections`). Every prompt for them ends with an
example of the answer: without one they do not know where a title ends and go on for thousands of words.

Each finished step is saved, for long recordings also each part, so pausing, quitting or losing the connection never starts over.

## Editing

The notes are one document, edited where it stands: a click puts the cursor into any text, table cell, caption
or box of a diagram. Return and Tab add lines, rows and items. "/" on an empty line, the plus beside a block or
a right click insert text, tables and diagrams at that place; blocks are moved by dragging their handle or with its menu.

Any words can be marked with the highlighter and given a comment. In the text this is
`^[words](marker: 'comment')` (`Models/Marks.swift`). Frames and arrows in a still are kept beside the text as
`NoteSection.marks`, in shares of the picture, so the still itself never changes; the AI places them in new notes where what the text is about is hard to find (not with the small models on this Mac, and it can be turned off; `Processing/Annotator.swift`) and when asked,
and they can be dragged, resized, renamed and removed. Every export carries both.

The editor is a [ProseMirror](https://prosemirror.net) page in `Editor/`, bundled with the app and shown in a
`WKWebView`. It has no access to the network. `NoteEditor` connects it to the app and `NoteTree` turns the notes
into its document and back; parts that were not edited are kept as written. After a change in `Editor/src`:

```bash
cd Editor && npm ci && npm run build
```

## Around the notes

- **Cards** (`Store/Cards.swift`): questions made from the notes or written by hand, each with the moment that answers it.
- **Recording** (`Processing/Recorder.swift`): a window or the screen with its sound, sound alone, or the microphone.
  macOS shows its own picker for what is recorded. The file is written in pieces of five seconds, so little is lost if
  the app is cut off; at the end both sides are mixed into one track and the recording goes to the queue. Files are in `~/Movies/Reelread`.
- **Costs** (`Processing/Usage.swift`): every request notes what it used, with the video it was for. Prices are the ones
  published on 29 December 2026 and have to be updated by hand in `Price`. Estimates leave out translation.
- **Backup** (`Store/Backup.swift`): off until it is turned on. Once a day a copy of the database and any new stills go to
  `Reelread` in iCloud Drive; the last 7 are kept, and stills they share only once. A restored copy takes the place of the library at the
  next start, and the one before stays beside it. The video files are not included.

| Folder | Contents |
| --- | --- |
| `Processing` | Scenes, sound, the AI services, the queue |
| `Local` | Models on this Mac: which, their download, speech and writing |
| `Store` | SQLite library, editing and undo, chat |
| `Support` | Export, subtitles, keychain, translations |
| `Views` | Interface |

## Privacy

- The original file is never changed or uploaded. Only letting the AI watch it sends a small copy.
- With Gemini, sound and the chosen stills go directly from the Mac to Google, using the person's own
  key; with OpenAI, subtitles and stills go to OpenAI, but no sound. The app asks for both to be deleted
  when it is done. What a custom service keeps is up to that service.
- With this Mac, nothing leaves it. The only connection is the download of the models.
- Keys are stored in the keychain, the library in `~/Library/Application Support/OmniVideo AI`
  (the app's earlier name, kept so existing libraries are still found).

## Known limits

- macOS cannot play WebM and MKV. The app makes a copy with the ffmpeg inside it (`Tools/ffmpeg`,
  built by `Scripts/build-ffmpeg.sh`, LGPL). H.264 and HEVC are only repackaged; VP8, VP9 and AV1
  are encoded again, which takes time and space.
- The app is signed for local use only. Giving it to other people without a warning from macOS
  needs an Apple Developer account, a Developer ID signature and notarization.
- It does not use the App Sandbox, which the Mac App Store requires.

## Checking the interface

Debug builds read these variables, which release builds do not contain:

- `OMNI_LIBRARY`: folder for a throwaway library; backups then go to `backups` beside it
- `OMNI_API_KEY`: key to use instead of the keychain; empty means none
- `OMNI_API_BASE`: address of a stand-in for Gemini and OpenAI
- `OMNI_MODELS`: folder of models that are already there
- `OMNI_MEMORY`: memory in GB of the Mac to pretend to be
- `OMNI_STEPS`: file with steps to perform and pictures to take, see `App/DebugDriver.swift`

## License

[MIT](LICENSE). The app also contains FFmpeg, dav1d, llama.cpp, WhisperKit, Sparkle, ProseMirror and other software under
their own licenses, see [Tools/Licenses.txt](Tools/Licenses.txt), [Tools/EngineLicenses.txt](Tools/EngineLicenses.txt) and
[EditorLicenses.txt](OmniVideo/Resources/EditorLicenses.txt).
