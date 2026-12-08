"""Render a landscape discussion clip locally using the existing analysis runtime."""
import json
import math
from pathlib import Path
import re
import subprocess
import sys
import wave

import imageio_ffmpeg
import numpy as np

from analyze import emit, headline, transcribe
from setup import terminate_with_children
from narration import narrate
from vocals import separate

FF = imageio_ffmpeg.get_ffmpeg_exe()

RATE = 48000


def ff(args, cwd=None):
    subprocess.run([FF, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", *args],
                   cwd=cwd, check=True)


def effects(path, length, accent, intro):
    bed = np.zeros(int((length + 0.05) * RATE), dtype=np.float32)

    def note(at, duration, pitch, level, decay, glide=0):
        start = max(0, int(at * RATE))
        count = min(int(duration * RATE), len(bed) - start)
        if count <= 0:
            return
        t = np.arange(count) / RATE
        hz = 440 * 2 ** ((pitch - 69) / 12)
        phase = 2 * np.pi * (hz * t + glide * t * t)
        envelope = np.minimum(t / 0.012, 1) * np.exp(-t * decay) * np.minimum((duration-t)/0.025, 1)
        bed[start:start+count] += (np.sin(phase) + 0.18*np.sin(phase*2)) * level * envelope

    for at in [intro-0.14, accent]:
        note(at, 0.19, 77, 0.095, 13, 360)
    fade = min(len(bed), int(0.45 * RATE))
    bed[-fade:] *= np.linspace(1, 0, fade)
    with wave.open(str(path), "wb") as output:
        output.setparams((1, 2, RATE, 0, "NONE", ""))
        output.writeframes((bed * 32767).astype("<i2").tobytes())


def timecode(t):
    cs = round(max(0, t) * 100)
    return f"{cs//360000}:{cs//6000%60:02}:{cs//100%60:02}.{cs%100:02}"


def safe(text):
    return re.sub(r"[{}\\\r\n]", "", text).strip()


def captions(item, rows, source_name, intro):
    cues = []
    for row in rows:
        text = safe(row["text"])
        # Use the source title to disambiguate homophones in game commentary.
        for reference, heard in [("貔貅", "皮修"), ("血赚", "血转"), ("神兜兜", "神兽兽")]:
            if reference in source_name:
                text = text.replace(heard, reference)
        # Whisper can emit a repeated token for an entire music/noise interval.
        if re.search(r"(.{1,8})\1{6,}", text):
            continue
        chunks = [p for p in re.split(r"[，,。！？!?；;]+", text) if p.strip()]
        phrases = []
        for chunk in chunks:
            chunk = chunk.strip()
            count = max(1, math.ceil(len(chunk) / 16))
            width = max(1, math.ceil(len(chunk) / count))
            phrases.extend(chunk[i:i+width] for i in range(0, len(chunk), width))
        start = max(item["start"], row["start"]) - item["start"]
        end = min(item["end"], row["end"]) - item["start"]
        if not phrases or end <= start:
            continue
        total = sum(map(len, phrases))
        cursor = start
        for phrase in phrases:
            finish = cursor + (end-start) * len(phrase)/total
            cues.append((intro+cursor, intro+finish, phrase))
            cursor = finish
    return cues


def ass_color(rgb):
    # Swift sends sRGB as 0xRRGGBB. ASS stores the three bytes in reverse.
    return f"&H{rgb & 255:02X}{rgb >> 8 & 255:02X}{rgb >> 16 & 255:02X}&"


def intro_art(add, title, intro, color, style):
    text = safe(title).strip() or "精彩片段"
    first, _, second = text.partition("，")
    if first and second and max(len(first), len(second)) <= 18:
        lines = [first, second]
    elif len(text) > 13:
        width = math.ceil(len(text) / (3 if len(text) > 34 else 2))
        lines = [text[i:i+width] for i in range(0, len(text), width)]
    else:
        lines = [text]
    # Reserve the bottom half for the speaker. Frame zero must contain all lines.
    y = 90
    for line in lines:
        size = min(135 if len(lines) == 3 else 190, 1640 // len(line))
        y += size // 2
        base = rf"\an5\pos(960,{y})\fs{size}\b1\shad0\fad(0,150)\1c{color}"
        if style == "comic":
            base += r"\frz2\fax-0.11"
            add(0, intro, base + r"\bord19\3c&H140C12&\4a&H00&\4c&H140C12&\xshad6\yshad14", line)
            add(0, intro, base + r"\bord14\3c&HFFFFFF&", line, 2)
        elif style == "glow":
            add(0, intro, base + rf"\3c{color}\bord18\blur22", line)
        add(0, intro, base + r"\3c&H100C10&\bord9", line, 3)
        y += size // 2 + 44


def contrast_pair(cues):
    """Match an earlier claim and a later qualification in spoken order."""
    pairs = [
        (r"最准|还挺准", r"不太一样|不一样|不一致"),
        (r"血赚|不亏|划算", r"亏了|不值得|太贵"),
        (r"没问题|没关系|同意了", r"不同意|反对|不行"),
        (r"羡慕|轻松", r"造谣|造謠|很累|努力"),
        (r"三十岁|三十整|三十多", r"二十九"),
    ]
    for before, after in pairs:
        first = None
        for start, _, text in cues:
            if first:
                match = re.search(after, text)
                if match and not text[:match.start()].endswith(("没", "不", "不是")):
                    return start, first, match[0]
            match = re.search(before, text)
            if match and not first and not text[:match.start()].endswith(("没", "不", "不是")):
                first = match[0]
    return None


def comparison_card(add, pair, duration):
    start, before, after = pair
    end = min(duration, start + 2.15)
    for i, (label, color) in enumerate([(before, "94F3FF"), (after, "B9F778")]):
        x = 720 + 480 * i
        show = start + 0.16 * i
        move = rf"\move({x},193,{x},165,0,170)\fad(95,180)"
        add(show, end, move + rf"\p1\bord4\3c&H{color}&\1c&H251B13&\1a&H15&\shad3",
            "m 18 0 l 403 0 385 124 0 124", 2)
        add(show, end, move + rf"\fs78\bord0\shad0\1c&H{color}&", label, 3)
    add(start, end, r"\pos(960,165)\fs62\bord5\shad1\fad(100,180)", "→", 3)


def belt_sequence(cues, title):
    """Match a spoken count-up with a repeated price, without assuming timestamps."""
    if not re.search(r"腰带|愤怒放下", title + "".join(c[2] for c in cues)):
        return []
    steps = []
    for start, end, text in cues:
        match = re.search(r"([一二两三123])条.*?([0-9]+多?|[一二三四五六七八九十百千万]+多?)", text)
        if not match:
            continue
        count = {"一": 1, "二": 2, "两": 2, "三": 3}.get(match[1], match[1])
        if int(count) == 1:
            steps = [(start, end, match[2])]
        elif (steps and int(count) == len(steps) + 1 and start - steps[-1][1] < 1
              and match[2] == steps[0][2]):
            steps.append((start, end, match[2]))
            if len(steps) == 3:
                return steps
    return []


def belt_animation(add, steps):
    start, end = steps[0][0], steps[-1][1]
    panel = r"\pos(960,191)\p1\bord5\shad5\1c&H291D1B&\3c&H80D7FF&\fad(90,130)"
    add(start, end, panel, "m 24 0 l 873 0 898 24 898 166 874 190 24 190 0 166 0 24", 2)
    add(start, end, r"\pos(1226,139)\fs40\fsp6\bord0\shad0\1c&HE9E5DC&\fad(90,130)", "总价", 3)
    pop = r"\fscx68\fscy68\t(0,130,\fscx111\fscy111)\t(130,260,\fscx100\fscy100)"
    for i, (at, stop, price) in enumerate(steps):
        x = 620 + i * 170
        if i:
            add(start, at, rf"\pos({x},193)\p1\bord3\shad0\1c&H433737&\3c&H716160&\fad(100,0)",
                "m 0 0 l 36 10 104 10 140 0 140 50 104 61 36 61 0 50")
        icon = rf"\move({x},165,{x},193,0,145)\p1\shad0\fad(55,110)" + pop
        add(at, end, icon + r"\1c&H4530AB&\3c&HFFFFFF&\bord5",
            "m 0 0 l 36 10 104 10 140 0 140 50 104 61 36 61 0 50", 3)
        add(at, end, icon + r"\1c&H4BCFFF&\3c&H122866&\bord4",
            "m 0 39 l 13 11 31 12 43 0 55 12 73 11 86 39 66 68 43 78 20 68", 4)
        add(at, end, icon + r"\1c&H9BEE43&\3c&H384420&\bord5",
            "m 0 22 l 19 0 38 22 19 44", 5)
        add(at, stop, r"\pos(1226,222)\fs96\bord0\shad0\1c&H54E5FF&" + pop, price, 4)


def make_overlay(path, title, cues, duration, accent, sticker, intro, pair, appearance=None):
    header = """[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080
ScaledBorderAndShadow: yes
WrapStyle: 2

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Base,Heiti SC,58,&H00FFFFFF,&H00FFFFFF,&H00201C18,&H70201C18,-1,0,0,0,100,100,0,0,1,3,1,5,40,40,40,1
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""
    events = []
    def add(a,b,style,text,layer=1):
        events.append(f"Dialogue: {layer},{timecode(a)},{timecode(b)},Base,,0,0,0,,{{{style}}}{text}")
    appearance = appearance or {}
    style = appearance.get("style", "comic")
    title_color = ass_color(appearance.get("titleColor", 0xFFE600))
    subtitle = ass_color(appearance.get("subtitleColor", 0xFFFFFF))
    emphasis_color = "&H59DDFF&" if subtitle == "&HFFFFFF&" else subtitle
    price_color = "&H9BEE43&" if subtitle == "&HFFFFFF&" else subtitle
    intro_art(add, title, intro, title_color, style)
    caption_style = rf"\pos(960,942)\fs60\bord5\1c{subtitle}\3c&H0D090E&"
    if style == "comic":
        caption_style += r"\fax-0.07\shad4\4a&H00&\4c&H0D090E&"
    elif style == "glow":
        caption_style += r"\shad0"
    steps = belt_sequence(cues, title)
    if steps:
        belt_animation(add, steps)
    emphasis = re.compile("真来了|真的假的|够便宜|[一两二三123]条|血赚|不亏|划算|值得|反对|不同意|但是|不过|没亏|亏了|赚了")
    callout_shown = pair is not None or bool(steps)
    for a,b,text in cues:
        line = safe(text)
        if style == "glow":
            add(a, min(b, duration), caption_style + rf"\3c{subtitle}\bord8\blur12", line, 0)
        match = emphasis.search(line)
        if match:
            keyword = match.group()
            line = line[:match.start()] + r"{\1c" + emphasis_color + "}" + keyword + r"{\1c" + subtitle + "}" + line[match.end():]
            # Echo a spoken phrase once, away from the main reaction beat.
            if not callout_shown and a + 1.6 < accent and b - a > 0.7:
                stop = min(a + 1.15, b, duration)
                slide = r"\move(205,344,285,344,0,160)\frz6\fad(65,135)"
                add(a, stop, slide + r"\p1\bord5\3c&HFFFFFF&\1c&H59DDFF&\shad4",
                    "m 0 7 l 286 0 276 100 64 100 30 126 38 100 6 104", 2)
                add(a, stop, r"\move(205,332,285,332,0,160)\frz6\fad(65,135)\fs60\bord0\shad0\1c&H28221B&",
                    keyword + "！", 3)
                callout_shown = True
        if steps and steps[0][0] <= a < steps[-1][1]:
            line = line.replace(steps[0][2], r"{\1c" + price_color + "}" + steps[0][2] + r"{\1c" + subtitle + "}")
        add(a,min(b,duration),caption_style,line)
    # An original cut-paper reaction face with an irregular white edge and ink features.
    start, end = accent, min(duration, accent+1.35)
    reaction = next((c for c in cues if re.search("真来了|真的假的|没想到|怎么可能", c[2])
                     and (not steps or c[0] >= steps[-1][1] - 0.01)), None)
    if reaction:
        start, end = reaction[0], min(duration, reaction[0] + 1.22)
        burst = r"\move(363,470,363,395,0,170)\frz12\fad(50,140)\fscx55\fscy55\t(0,150,\fscx115\fscy115)\t(150,260,\fscx100\fscy100)"
        add(start, end, burst + r"\p1\bord7\shad5\1c&H2D5BF9&\3c&HFFFFFF&",
            "m 0 80 l 63 70 38 9 118 45 156 0 189 43 258 12 234 70 296 90 236 116 260 169 185 143 144 190 115 143 32 173 62 114", 3)
        add(start, end, burst + r"\fs103\bord6\shad1\1c&HFFFFFF&", "？！", 4)
    if not steps and pair and not reaction:
        comparison_card(add, pair, duration)
    elif not steps and not reaction and end-start > 0.2:
        anchor = (r"\an7\move(204,360,230,330,0,170)\frz14\fad(55,140)"
                  r"\fscx65\fscy65\t(0,170,\fscx112\fscy112\frz2)"
                  r"\t(170,300,\fscx100\fscy100\frz5)")
        polygon = "m 4 12 l 28 16 42 0 63 14 90 6 98 27 119 36 110 57 121 76 100 87 91 106 65 99 44 112 30 91 7 91 13 64 0 46 14 34"
        add(start,end,anchor+r"\p1\1c&H8DF8D5&\3c&HFFFFFF&\bord6\shad3",polygon,2)
        add(start,end,anchor+r"\p1\bord0\shad0\1c&H28221B&",
            "m 33 40 l 44 40 44 52 33 52 m 74 40 l 85 40 85 52 74 52 m 46 67 b 54 78 67 78 75 64 l 71 62 b 64 68 56 70 50 64",3)
        add(start,end,r"\an8\move(295,485,295,460,0,210)\fs44\bord4\fad(80,140)",sticker,3)
    path.write_text(header+"\n".join(events)+"\n",encoding="utf-8")


def render(job, temp):
    item = job["item"]
    start, span = item["start"], item["end"] - item["start"]
    if span <= 0:
        raise ValueError("所选片段为空。")
    rows = item.get("captions")
    if rows is None:
        emit(status="正在读取原声字幕…")
        rows = [r for r in transcribe(job["source"], job["duration"]) if r["end"] > start and r["start"] < start+span]
    title = safe(job.get("title") or headline(item))
    emit(status="正在制作开场口播与配乐…")
    samples, rate = narrate(temp / "voice.wav", title, job.get("speaker"), speed=1.3)
    # Include the lead-in and a small breath before the original speaker.
    intro = math.ceil((len(samples) / rate + 0.22) * 30) / 30
    cues = captions(item, rows, Path(job["source"]).stem, intro)
    if not cues:
        raise ValueError("未识别到可用的对白字幕，请选择有清晰原声的片段。")
    accent_cue = next((c for c in cues if re.search("不亏|值得|反对|不同意|但是|不过|比.{1,6}好",c[2])),cues[len(cues)//2])
    pair = contrast_pair(cues)
    accent = pair[0] if pair else accent_cue[0]
    reaction = next((a for a, _, text in cues if "真来了" in text), None)
    if reaction is not None:
        accent = reaction
    sticker = "值吗？" if re.search("值|亏|赚|划算",item["quote"]) else "听听理由"
    effects(temp/"effects.wav", intro+span, accent, intro)
    # Cleyton Kauffman, Children's March Theme (CC0), OpenGameArt.
    music = Path(job.get("music") or Path(__file__).with_name("Childrens March Theme.ogg")).resolve()
    if not music.is_file():
        raise ValueError("找不到选中的配乐，请重新选择。")
    vocal_input = []
    body = "1:a:0"
    if job.get("isolateVocals", True):
        emit(status="正在分离原片人声与背景音乐…")
        separate(job["source"], start, span, temp / "vocals.f32")
        vocal_input = ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", "vocals.f32"]
        body = "5:a"
    make_overlay(temp/"overlay.ass",title,cues,intro+span,accent,sticker,intro,pair,job.get("appearance"))
    preview_time = min(start+max(0,span-intro),start+accent-intro)
    emit(status="正在合成16:9 横屏画面、贴纸和字幕…")
    trim = job.get("trim", {})
    top, bottom = trim.get("top", 0), trim.get("bottom", 0)
    crop = ""
    if top or bottom:
        crop = f"crop=iw:ih-ceil(ih*{top}/2)*2-ceil(ih*{bottom}/2)*2:0:ceil(ih*{top}/2)*2,"
    # Animate the footage before compositing so captions stay fixed and sharp.
    beat = max(0, accent - intro)
    intro_zoom = f"0.045*(1-cos(PI*max(0,t-0.4)/{max(0.1, intro-0.4)}))/2"
    strength = 0.07 if pair else 0.045
    reaction_zoom = f"{strength}*pow(sin(PI*clip((t-{beat:.4f}+0.35)/1.65,0,1)),2)"
    filters = []
    for i in (0,1):
        timing = f"tpad=start_mode=clone:start_duration=0.4:stop_mode=clone:stop_duration={intro},trim=duration={intro},eq=brightness=-0.12:saturation=0.82," if i == 0 else ""
        zoom = intro_zoom if i == 0 else reaction_zoom
        filters.append(
            f"[{i}:v]fps=30,{timing}setpts=PTS-STARTPTS,{crop}"
            "hqdn3d=1.1:0.9:1.6:1.2,scale=trunc(ih*dar/2+0.5)*2:ih:flags=lanczos,setsar=1,"
            "scale=1920:1080:force_original_aspect_ratio=increase:force_divisible_by=2:flags=lanczos,"
            "crop=1920:1080,setsar=1,unsharp=5:5:0.42:3:3:0,eq=contrast=1.025:saturation=1.035,"
            f"scale=w='1920+4*round(480*({zoom}))':h=-2:eval=frame,"
            f"crop=1920:1080:exact=1,setsar=1,format=yuv420p[v{i}]"
        )
    filters.extend(["[v0][v1]concat=n=2:v=1:a=0,ass=overlay.ass[v]",
        f"[2:a]loudnorm=I=-13:TP=-1.5:LRA=7,aresample=48000,adelay=80,apad,atrim=duration={intro},aformat=channel_layouts=stereo[intro]",
        f"[{body}]loudnorm=I=-16:TP=-1.5:LRA=8,aresample=48000,apad,atrim=duration={span},aformat=channel_layouts=stereo[body]",
        "[intro][body]concat=n=2:v=0:a=1,asplit[voice][key]",
        f"[3:a]atrim=duration={intro+span},asetpts=PTS-STARTPTS,loudnorm=I=-26:TP=-4:LRA=7,"
        f"aresample=48000,afade=t=in:d=0.25,afade=t=out:st={intro+span-0.65}:d=0.65,aformat=channel_layouts=stereo[music]",
        "[music][key]sidechaincompress=threshold=0.09:ratio=2.5:attack=15:release=320[duck]",
        "[voice][duck][4:a]amix=inputs=3:normalize=0:duration=first,alimiter=limit=0.91:level=0:latency=1[a]"])
    ff(["-ss",str(preview_time),"-t",str(min(intro,start+span-preview_time)),"-i",job["source"],
        "-ss",str(start),"-t",str(span),"-i",job["source"],"-i","voice.wav","-stream_loop","-1","-i",str(music),
        "-i","effects.wav",*vocal_input,
        "-filter_complex_threads","3","-filter_complex",";".join(filters),"-map","[v]","-map","[a]",
        "-c:v","libx264","-threads","4","-preset","fast","-crf","17","-c:a","aac","-b:a","192k",
        "-movflags","+faststart+use_metadata_tags","-metadata",f"title={title}",
        "-metadata","comment=开场含AI合成口播；字幕由语音识别生成。","render.mp4"],temp)


if __name__ == "__main__":
    terminate_with_children()
    try:
        job_file = Path(sys.argv[1]).resolve()
        render(json.loads(job_file.read_text()),job_file.parent)
    except Exception as exc:
        emit(error=str(exc) or type(exc).__name__)
        sys.exit(1)
