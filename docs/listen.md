---
title: Listen (meetings)
nav_order: 3
---

# Listen: whole-meeting transcripts

Listen records a meeting or a talk and writes a transcript as it goes, with a timestamp on
each paragraph.

**Listen hears both sides.** It records your microphone and, with **Listen Includes System
Audio** on in the menu (the default), what your Mac is playing, so the other people on a
call are in the transcript even when you wear headphones. On macOS 14.2 and later the first
Listen asks to **Allow** System Audio Recording; Spiel doesn't need to record your
screen for this, and the screen-recording indicator stays off. (On older macOS, system audio
needs Spiel on in Privacy & Security → Screen & System Audio Recording.)

## Who said what

After you stop, Spiel adds speaker labels to the saved transcript, usually within a few
seconds. The panel says **Labelling speakers…** until they're in, then shows them too. You get
**Me** for your lines and **Speaker 1**, **Speaker 2** … for everyone else. For **Me**,
choose **Set Up Your Voice…** from the menu once, click **Start**, wait for **Speak now** and
read the short text aloud (about 25 seconds). Spiel keeps a voice print made of numbers, never the recording. The speaker model
is a one-time download of about 21 MB. To turn labels off, uncheck **Label Speakers** in the
menu.

The transcript is saved before labelling starts, so if labelling doesn't work you still have
the plain text. If only one voice is heard, and it isn't yours, nothing is labelled.

## Start and stop

Press **⌘⇧L** (Command-Shift-L), or choose **Start Listening** from the menu. A panel opens
at the right edge of the screen with an editable title (filled in from the frontmost
window; Teams puts the meeting name there), a level meter so you can see it's hearing you,
a running counter like `Listening · 47:12 · 6,200 words`, and the transcript itself,
growing paragraph by paragraph.

It keeps going until you press **⌘⇧L** again or click **Stop**. To pause, click **Pause** in
the panel or choose **Pause Listening** from the menu; the button becomes **Resume**.

Dictation doesn't work while Listen is running, because both use the microphone.

## When you stop

The panel shows a summary with three buttons. **Copy** puts the text on the clipboard
without the timestamps, **Open** opens the file, and **Done** closes the panel.

To have something happen automatically every time, see
[Run a Shortcut when Listen stops](shortcuts.md).

## Transcribe a recording

Choose **Transcribe Audio File…** from the menu to turn an audio or video file into the same
kind of transcript, in the same panel and the same folder. **Label Speakers** covers these
too: the transcript is saved first, then the labels are added.

## Where transcripts go

Each meeting is saved as a text file in **Documents → Spiel → Transcripts**, named with the
date, time and title, like `2026-10-27 1000 Weekly sync.md`. Choose **Open Transcripts
Folder** from the menu to get there. If you rename the meeting, the file is renamed too.
Spiel saves as it goes and keeps transcripts until you delete them. It doesn't save the
audio.

The `.md` means Markdown, which is plain text. Any text editor opens it, including
TextEdit, and apps like Obsidian or Bear show it formatted. The file starts with a short
header (title, times, length, word count, microphone and engine), and each paragraph
starts with its time into the meeting:

```
[31:07] So the plan for Thursday is…

[31:40] Right, and the venue is booked.
```

Pauses and microphone changes get their own lines, like `[paused 4 min]`. The full header is
in [What's in the transcript](shortcuts.md#whats-in-the-transcript).

## Screenshots

While Listen is recording or paused, press **⌃⌥⌘S** (Control-Option-Command-S), click the
camera button in the panel, or choose **Take Screenshot** from the menu. The pointer becomes
a camera: click the window you want (the meeting app, a shared slide) and Spiel saves just
that window. Press Space to drag a box instead, or Esc to cancel.

The image goes in a folder next to the transcript with the same name, and the transcript
gets an image line at that moment, so Markdown apps show it inline. If you move or send the
`.md` file, move or send that folder with it, or the images won't show.

The first screenshot asks for permission to record the screen (System Settings →
Privacy & Security → Screen & System Audio Recording), and macOS may ask you to reopen Spiel afterwards.

### Advanced

- Spiel writes the file every 30 seconds and at the end of every paragraph, so a crash late
  in a meeting loses at most the paragraph in progress.
- If ⌃⌥⌘S is already taken by Dictation or Listen, the screenshot key becomes ⌃⌥⌘2. You
  can change it in Settings → General → Shortcuts → **Screenshot**.
