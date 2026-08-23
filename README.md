# Recorder

A Mac app for recording a call and keeping track of what you meant to say.

While you talk, it records both sides of the conversation, writes a transcript that says who said what, and ticks off points from a checklist as you cover them. The checklist is the useful part: you can see, mid-call, which of your points you have forgotten.

## What you get

Each session produces two files, named after the date and time:

- A WAV recording
- A text transcript

## Before the first use

**Permissions.** The first time you press Record, macOS asks for Screen Recording and Microphone access. Screen Recording sounds alarming but it is how the app hears the other person — their voice comes out of your speakers, and this is the only way macOS lets an app capture that. Approve both, then quit and reopen the app.

**An API key, if you want the checklist.** Put an Anthropic API key in a file called `.recorder-api-key` in your home folder. Without it, everything else still works; the checklist just will not tick anything off.

```
printf '%s' 'sk-ant-...' > ~/.recorder-api-key
```

## The discussion guide

A plain text file with one point per line. Blank lines are ignored, and so are lines starting with `#`.

```
# Photoshoot pitch

The photoshoot is free and you get one free digital picture
This is not a collab
The shoot will take place in central London
```

Click **Choose file…** in the Discussion Guide panel to load it. The app remembers it between sessions, and **Reload** picks up any edits.

## Recording

Press **Record**, choose where to save, and talk. Press **Stop** when you are done. The space bar works as a shortcut for both.

While recording you will see the two level meters moving, the transcript filling in, and points ticking off as you cover them. A point, once ticked, stays ticked.

Stopping takes a few seconds while the recording is combined into one file.

## If something goes wrong

**No transcript?** Transcription needs a speech model that macOS downloads the first time you open the app. If it was not ready, or it stopped partway, use **Transcribe a file…** in the transcript panel to produce one from a finished recording. It is slower but more accurate than doing it live.

## Worth knowing

The transcript is sent to Anthropic every fifteen seconds so the checklist can be updated. Only the points you have not yet covered are sent. If that is not something you want for a particular conversation, do not load a guide, and nothing is sent anywhere.

Everything else — the recording and the transcription — happens on your Mac and does not leave it.

## Requirements

macOS 26 or later.
