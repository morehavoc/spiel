#!/usr/bin/env python3
"""Makes the synthetic speaker-label test audio (0.6) with macOS `say` voices.

  python3 -I scripts/speaker-test-audio.py <out-dir>

Writes, 16 kHz mono WAV:
  meeting.wav        2-3 min, three voices (Daniel, Karen, Ralph) taking turns,
                     short replies included; meeting.json is the ground truth
                     (start, end, voice) for every turn.
  enroll-<Voice>.wav ~20 s of one voice reading different sentences than the
                     meeting (Daniel, Karen, Ralph, and Samantha, who is not in it).
  enroll2-<Voice>.wav a second, different enrolment clip of the meeting voices.

TTS voices are a weak proxy for real people: they are cleaner and more distinct.
Needs `say` and `ffmpeg`.
"""
import json
import os
import subprocess
import sys
import tempfile

RATE = 16000

MEETING = [
    ("Daniel", "Right, let's get started. The main thing today is the field data collection schedule for the spring survey."),
    ("Karen", "Sounds good. I pulled the numbers from last year, and we finished about two weeks late."),
    ("Ralph", "That was mostly the weather. We lost almost ten days in April to rain."),
    ("Daniel", "Okay. So should we build in a buffer this time?"),
    ("Karen", "Yes."),
    ("Ralph", "I think a week is enough. More than that and the crews sit around."),
    ("Daniel", "Fair. Karen, can you update the plan with a one week buffer?"),
    ("Karen", "Sure. I'll have it done by Thursday."),
    ("Ralph", "Nice."),
    ("Daniel", "Next item. The tablets. Half of them still run the old version of the collection app."),
    ("Ralph", "I can update them on Monday. It takes about twenty minutes each."),
    ("Karen", "Do we need new cases too? Two of them cracked last season."),
    ("Daniel", "Let's order four new cases, just to be safe."),
    ("Ralph", "Agreed."),
    ("Karen", "I'll put in the order this afternoon."),
    ("Daniel", "Great. Last thing is training. The new hires start in March."),
    ("Ralph", "I can run the field session if someone else covers the software walkthrough."),
    ("Karen", "I'll take the software part. I wrote most of those docs anyway."),
    ("Daniel", "Perfect. That covers everything on my list."),
    ("Ralph", "Me too."),
    ("Karen", "One more question. Are we still meeting every Tuesday?"),
    ("Daniel", "Let's move it to Wednesday mornings starting next week."),
    ("Ralph", "Wednesday works for me."),
    ("Karen", "Same here. Sounds good."),
    ("Daniel", "Thanks everyone, see you next week."),
]
GAPS = [0.6, 0.4, 1.0, 0.3, 0.8, 0.5, 1.2, 0.4, 0.7, 0.3]

ENROLL = {
    "Daniel": "The quick brown fox jumps over the lazy dog. My favourite season is autumn, when the leaves turn orange and the air gets crisp. "
              "I usually walk to work along the river, and on weekends I like to cook something slow, like a stew or a roast. "
              "Last summer I finally learned to sail, which was harder than it looked.",
    "Karen": "I grew up near the coast, so I still miss the sound of the ocean at night. These days I spend most evenings reading, "
             "usually mystery novels, and I try to go for a swim before breakfast. My sister keeps telling me to take up gardening, "
             "but I have never kept a plant alive for more than a month.",
    "Ralph": "Every morning I make coffee the same way, with a pour over and a little too much sugar. Then I check the weather, "
             "because I ride my bike almost everywhere. I have been fixing up an old truck in the garage for three years now, "
             "and it still does not start on cold days.",
    "Samantha": "The library opens at nine on weekdays and ten on Saturdays. I like to get there early, find a table by the window, "
                "and work through my email before it gets busy. In the afternoon I usually take a long walk through the park "
                "and listen to a podcast about history or science.",
}
ENROLL2 = {
    "Daniel": "Our neighbours have a very loud dog that barks at every delivery truck. I have started leaving notes for the drivers, "
              "asking them to leave packages at the side gate. It mostly works, though the dog has learned that trick too.",
    "Karen": "When I travel, I always pack the night before and then repack in the morning. I like small hotels better than big ones, "
             "and I always ask the staff where they eat. That is how I found the best noodle shop I have ever been to.",
    "Ralph": "The hardware store downtown is closing after forty years. I bought my first toolbox there, and the owner taught me "
             "how to sharpen a chisel properly. I am going to miss wandering the aisles on Saturday mornings.",
}


def say(voice, text, path):
    aiff = path + ".aiff"
    subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-i", aiff, "-ar", str(RATE), "-ac", "1",
                    "-c:a", "pcm_s16le", path], check=True)
    os.remove(aiff)


def duration(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of",
                          "default=nw=1:nk=1", path], capture_output=True, text=True, check=True).stdout
    return float(out.strip())


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "speaker-test"
    os.makedirs(out, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        parts, truth, t = [], [], 0.5
        silence = os.path.join(tmp, "lead.wav")
        subprocess.run(["sox", "-n", "-r", str(RATE), "-c", "1", "-b", "16", silence, "trim", "0", "0.5"], check=True)
        parts.append(silence)
        for i, (voice, text) in enumerate(MEETING):
            clip = os.path.join(tmp, f"t{i:02d}.wav")
            say(voice, text, clip)
            d = duration(clip)
            truth.append({"start": round(t, 3), "end": round(t + d, 3), "voice": voice, "text": text})
            parts.append(clip)
            t += d
            gap = GAPS[i % len(GAPS)]
            g = os.path.join(tmp, f"g{i:02d}.wav")
            subprocess.run(["sox", "-n", "-r", str(RATE), "-c", "1", "-b", "16", g, "trim", "0", str(gap)], check=True)
            parts.append(g)
            t += gap
        subprocess.run(["sox", *parts, os.path.join(out, "meeting.wav")], check=True)
        with open(os.path.join(out, "meeting.json"), "w") as f:
            json.dump(truth, f, indent=1)
    for voice, text in ENROLL.items():
        say(voice, text, os.path.join(out, f"enroll-{voice}.wav"))
    for voice, text in ENROLL2.items():
        say(voice, text, os.path.join(out, f"enroll2-{voice}.wav"))
    for name in sorted(os.listdir(out)):
        if name.endswith(".wav"):
            print(f"{name}: {duration(os.path.join(out, name)):.1f} s")


if __name__ == "__main__":
    main()
