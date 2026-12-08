"""Editable timeline. Times and source offsets are in seconds."""
import json
import uuid
from pathlib import Path


def create_tracks(folder, title, intro, span, cues, decorations, focus, ff, timecode):
    duration = intro + span
    tracks = []

    def clip(kind, start, end, text, source=0, group=-1):
        if end > start:
            tracks.append(dict(id=str(uuid.uuid4()), kind=kind, start=start, end=end,
                               text=text, source=source, volume=1, group=group))

    clip("title", 0, intro, title)
    for a, b, text in cues:
        clip("subtitle", a, min(b, duration), text)
    groups = []
    for a, b, style, text, layer in sorted(decorations, key=lambda row: row[0]):
        if not groups or a >= groups[-1]["end"] - 0.001:
            groups.append(dict(start=a, end=b, events=[]))
        group = groups[-1]
        group["end"] = max(group["end"], b)
        group["events"].append([a-group["start"], b-group["start"], style, text, layer])
    header = (folder / "overlay.ass").read_text().split("Dialogue:")[0]
    for index, group in enumerate(groups):
        clip("sticker", group["start"], min(group["end"], duration), "贴纸", group=index)
        rows = [f"Dialogue: {layer},{timecode(a)},{timecode(b)},Base,,0,0,0,,{{{style}}}{text}"
                for a,b,style,text,layer in group["events"]]
        (folder/"sticker.ass").write_text(header + "\n".join(rows) + "\n")
        sample = min(0.3, (group["end"] - group["start"]) / 2)
        ff(["-f", "lavfi", "-i", "color=black@0:s=960x540:r=30,format=rgba",
            "-vf", f"setpts=PTS+{sample}/TB,ass=sticker.ass:alpha=1", "-frames:v", "1",
            f"sticker-{index}.png"], folder)
    for kind, label in [("video", "正文"), ("voice", "原声")]:
        clip(kind, 0, intro, "开场" if kind == "video" else "口播")
        clip(kind, intro, duration, label, intro)
    clip("music", 0, duration, "背景音乐")
    clip("effects", 0, duration, "音效")
    (folder / "tracks.json").write_text(json.dumps(tracks, ensure_ascii=False))
    (folder / "decorations.json").write_text(json.dumps(dict(groups=groups, focus=focus)))


def write_overlays(request, folder, metadata, make_overlay, timecode):
    timeline = request["timeline"]
    cues = sorted((c["start"], c["end"], c["text"]) for c in timeline
                  if c["kind"] == "subtitle" and c["text"].strip())
    path = folder / "overlay.ass"
    make_overlay(path, "", cues, max(c["end"] for c in timeline), 0, "", 0, None,
                 request["appearance"], timeline=timeline)
    events = []
    for clip in request["timeline"]:
        kind = clip["kind"]
        a, b = clip["start"], clip["end"]
        if kind == "sticker":
            group = metadata["groups"][clip["group"]]
            for start, end, style, text, layer in group["events"]:
                left = max(a, a + start - clip["source"])
                right = min(b, a + end - clip["source"])
                if left < right:
                    events.append(f"Dialogue: {layer},{timecode(left)},{timecode(right)},Base,,0,0,0,,{{{style}}}{text}")
    with path.open("a") as output:
        output.write("\n".join(events) + "\n")


def export_tracks(request, folder, ff, make_overlay, timecode):
    source = Path(request["folder"])
    metadata = json.loads((source / "decorations.json").read_text())
    write_overlays(request, folder, metadata, make_overlay, timecode)
    clips = request["timeline"]
    duration = max(c["end"] for c in clips)
    filters = [f"color=black:s=1920x1080:r=30:d={duration}[canvas]",
               f"anullsrc=r=48000:cl=stereo:d={duration}[silence]"]
    video = "canvas"
    audio = ["[silence]"]
    streams = {"music": "1:a", "effects": "2:a", "voice": "0:a"}
    for i, clip in enumerate(clips):
        kind = clip["kind"]
        a, b = clip["start"], clip["end"]
        trim = f"start={clip['source']}:duration={b-a}"
        if kind == "video":
            filters.append(f"[0:v]trim={trim},setpts=PTS-STARTPTS+{a}/TB[cut{i}]")
            filters.append(f"[{video}][cut{i}]overlay=eof_action=pass:enable='gte(t,{a})*lt(t,{b})'[v{i}]")
            video = f"v{i}"
        elif kind in streams:
            filters.append(f"[{streams[kind]}]atrim={trim},asetpts=PTS-STARTPTS,"
                           f"volume={clip['volume']},adelay={round(a*1000)}:all=1[a{i}]")
            audio.append(f"[a{i}]")
    filters.append(f"[{video}]split[clean][art]")
    filters.append("[art]ass=overlay.ass[v]")
    left = round(metadata["focus"] * 1920 - 405)
    filters.append(f"[clean]trim=end_frame=1,crop=810:1080:{left}:0,scale=1080:1440,ass=mobile.ass[cover]")
    filters.append("".join(audio) + f"amix=inputs={len(audio)}:duration=first:normalize=0,"
                   "alimiter=limit=0.91:level=0:latency=1[a]")
    ff(["-i", str(source/"base.mp4"), "-i", str(source/"music.wav"), "-i", str(source/"effects.wav"),
        "-filter_complex_threads", "3", "-filter_complex", ";".join(filters),
        "-map", "[v]", "-map", "[a]", "-c:v", "libx264", "-threads", "4", "-preset", "fast",
        "-crf", "17", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart",
        "-metadata", "comment=开场含AI合成口播；字幕由语音识别生成。", "render.mp4",
        "-map", "[cover]", "-frames:v", "1", "-q:v", "2", "mobile.jpg"], folder)
    ff(["-i", "render.mp4", "-frames:v", "1", "-q:v", "2", "desktop.jpg"], folder)
