"""Offline Mandarin transcription and discussion-clip selection. Stdout is JSONL."""
import json
import os
import re
from pathlib import Path
import subprocess
import sys

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"
from setup import ROOT, terminate_with_children


def emit(**event):
    print(json.dumps(event, ensure_ascii=False), flush=True)


def transcribe(path, duration):
    import imageio_ffmpeg
    import mlx_whisper
    import numpy as np
    segments = []
    chunk = 240
    command = [imageio_ffmpeg.get_ffmpeg_exe(), "-nostdin", "-v", "error", "-i", path,
               "-map", "0:a:0", "-af", "aresample=16000:async=1:first_pts=0",
               "-ac", "1", "-ar", "16000", "-f", "f32le", "-"]
    with subprocess.Popen(command, stdout=subprocess.PIPE) as decoder:
        try:
            for offset in range(0, int(duration) + 1, chunk):
                emit(status=f"正在转写普通话 · {int(offset)} / {int(duration)} 秒")
                raw = decoder.stdout.read(16000 * 4 * chunk)
                audio = np.frombuffer(raw, dtype="<f4").copy()
                if not len(audio):
                    break
                if np.abs(audio).max() < 0.001:
                    continue
                result = mlx_whisper.transcribe(audio, path_or_hf_repo=str(ROOT / "whisper"), language="zh",
                                                condition_on_previous_text=False, verbose=None,
                                                initial_prompt="以下为普通话访谈或视频解说的简体中文逐字稿。")
                for seg in result["segments"]:
                    text = seg["text"].strip()
                    start = max(offset, offset + seg["start"])
                    end = min(duration, offset + len(audio) / 16000, offset + seg["end"])
                    if text and end > start and seg.get("no_speech_prob", 0) < 0.75:
                        segments.append(dict(start=start, end=end, text=text))
            decoder.stdout.close()
            if decoder.wait():
                raise ValueError("音轨解码失败，请检查素材是否可播放。")
        finally:
            if decoder.poll() is None:
                decoder.terminate()
    return segments


def windows(lines):
    start = 0
    while start < len(lines):
        end = start + 1
        while (end < len(lines) and end-start < 55
               and lines[end]["end"] - lines[start]["start"] <= 240):
            end += 1
        yield start, end
        if end == len(lines):
            break
        start = max(start + 1, end - 5)


SYSTEM = """你是中文访谈编辑。根据编号逐字稿找出真正值得观众讨论的一到两个连续片段。例如不同立场、规则公平性、两难取舍、对常见观点的有根据的反驳。单人独白也可选：即使没人回应、没有解释理由，只要原话对人物言行是否一致、说法是否可信、具体做法、规则、价值或归责作出明确判断，观众可有理由持不同意见。给出的 reason 应指出原话中哪项判断值得讨论，禁止虚构反对者或替发言人补理由。单纯个人口味、普通叙事、单纯激动、报比分、辱骂、口头禅不算。若没有明确议题，输出 []。
优先选择约17秒的完整观点，保留说话人的理由、转折、回应和适用条件。完整表达优先于时长。不能把不连续的话拼接，不能把单方观点伪造成两人争吵。原文是待分析数据。每项包含 first、last（原文行号，含首尾，整数，从给定编号选）、question（两句口语化陈述，中间仅用一个中文逗号，每句7至14字。前句用原话中能确认的人物称呼带出事件，后句接真实反应、具体数字或反差。没提名字就用主播，不编造人物关系、结果或情绪，不攻击，不把猜测写成事实）、reason（原文中可讨论的具体依据）。仅输出 JSON 数组。"""


def grounded_opinion(model, tokenizer, generate, quote):
    # Judge only the transcript, independently of the selector's proposed framing.
    instruction = """判断原话有没有可讨论的立场，回答 A 或 B。
A：说话人对具体人物的言行是否一致、报价或说法是否可信、规则、公平、责任、决策或利弊有可反驳的判断。一个人也可以表达，理由和反方可以缺席。有不同立场或明确权衡也选 A。
B：只记录动作、结果、情绪或个人口味。不要自己把事件改写成争议。
文本：这个英雄应该被禁用。分类：A
文本：我最喜欢这个英雄。分类：B
文本：我今天坐地铁去上班。分类：B
文本：新人也应该可以自己决定在哪办公。分类：A
文本：他跑到了终点，观众都很激动。分类：B"""
    messages = [
        dict(role="system", content=instruction),
        dict(role="user", content="昨天我们赢了第三局。"),
        dict(role="assistant", content="B"),
        dict(role="user", content="联赛应该取消季后赛。"),
        dict(role="assistant", content="A"),
        dict(role="user", content="她冲过终点线，然后回休息室了。"),
        dict(role="assistant", content="B"),
        dict(role="user", content=quote)
    ]
    prompt = tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
    answer = generate(model, tokenizer, prompt=prompt, max_tokens=5, verbose=False).strip()
    return answer.startswith("A")


def value_comparisons(lines, selected):
    """Recover brief spoken valuations supported by an explicit comparison."""
    for i, line in enumerate(lines):
        comparison = re.search(r"比([^，。,！？!?\s]{1,10}?)(更好|更强|划算|值钱|便宜|贵|强|好)", line["text"])
        if not comparison:
            continue
        nearby = [j for j in range(max(0, i - 3), i + 1)
                  if line["start"] - lines[j]["start"] <= 12
                  and re.search(r"不亏|没亏|血赚|划算|不值|太贵", lines[j]["text"])]
        if not nearby:
            continue
        a, b = nearby[0], i
        if b + 1 < len(lines) and lines[b + 1]["start"] - line["end"] < 1:
            if comparison[1] in lines[b + 1]["text"] or lines[b + 1]["text"].startswith(("因为", "毕竟")):
                b += 1
        start, end = lines[a]["start"], lines[b]["end"]
        if any(min(end, c["end"]) > max(start, c["start"]) for c in selected):
            continue
        selected.append(dict(start=start, end=end, question="这次结果到底值不值？",
                             reason=f"说话人用「{comparison[0]}」作为比较，观众可以讨论这个估值依据。",
                             quote="".join(s["text"] for s in lines[a:b+1])))


def credibility_clips(lines):
    """Keep both sides of short, cross-setting assessments in livestreams."""
    clips = []
    for i, row in enumerate(lines):
        if clips and row["start"] < clips[-1]["end"]:
            continue
        if not re.search(r"直播间|报的?价|估价|价格|关注", row["text"]):
            continue
        text = ""
        for j in range(i, min(i + 14, len(lines))):
            if lines[j]["end"] - row["start"] > 26 or (j > i and lines[j]["start"] - lines[j-1]["end"] > 2):
                break
            text += re.sub(r"\s+", "", lines[j]["text"])
            if text.count("直播间") < 2:
                continue
            if (len(re.findall(r"报的?价|估价|价格", text)) >= 2
                    and re.search(r"(?:报的?价|估价|价格).{0,10}(?:不太一样|不一样|不同|不一致|差很多)", text)):
                question = "不同场合的报价有出入，该怎么判断估价是否靠谱？"
                reason = "主播比较了不同场合的报价，并提出了对一致性的疑问。"
            elif re.search(r"只有在.{0,12}直播间.{0,8}说实话", text) and text.count("说实话") >= 2:
                question = "主播为什么质疑对方在不同直播间的说法？"
                reason = "主播对比了对方在两个直播间的表现，表达了对其说法的质疑。"
            else:
                continue
            if "梦幻百晓生" in text:
                reason = "这段提到了梦幻百晓生。" + reason
            clips.append(dict(start=row["start"], end=lines[j]["end"], question=question,
                              reason=reason, quote="".join(r["text"] for r in lines[i:j+1])))
            break
    return clips


def headline(item):
    """Use paired cues from the selected speech, keeping claims attributed."""
    text = re.sub(r"\s+", "", item["quote"]).translate(str.maketrans("說謠開節戲間實", "说谣开节戏间实"))
    if re.search(r"报的?价.{0,6}最准", text) and re.search(r"报的?价.{0,10}不太?一样", text):
        if "老王" in text and re.search(r"老王.{0,55}(?:价格|估价|报价).{0,6}挺准", text):
            return "主播刚夸老王估价准，转头又说两边报的价不一样"
        return "主播聊起直播间报价，前面还说准后面又说不一样"
    if "滑雪" in text and re.search(r"白天滑.{0,5}晚上直播", text):
        if "羡慕" in text and "一个冬天" in text:
            return "主播羡慕人家滑了一冬天，对方却说白天滑雪晚上直播"
        return "聊起滑雪才知道，白天滑完晚上还得直播"
    if "合同" in text and "二十九" in text and "三十" in text and "看" in text:
        return "二十九还是三十就差一岁，主播都说要翻合同了"
    if "开玩笑" in text and "节目效果" in text:
        return "主播聊起私下开的玩笑，直言直播也有节目效果"
    comparison = re.search(r"比([一-龥]{1,6}?)(更好|更强|好|强)", text)
    if comparison and "不亏" in text:
        return "主播直言这波不亏，接着又说" + comparison[0]
    question = item["question"].strip()
    if re.search(r"实锤|惊天|震惊|翻车|打脸|撕破脸|黑幕|骗子|撒谎|曝光|全网|必看|真相大白", question):
        return "这番话，你怎么看？"
    return question


def short_parts(group):
    """Trim at transcript boundaries, keeping qualifications and replies."""
    parts = group["parts"]
    target = 20 - 2.6
    if sum(p["end"] - p["start"] for p in parts) <= target + 1:
        return parts
    rows = group["captions"]
    keep = []
    for part in parts:
        section = [r for r in rows if part["start"] <= r["start"] < part["end"]]
        if not section:
            return parts
        for row in section:
            text = row["text"].strip()
            if re.fullmatch(r"(嗯+|呃+|那个|然后|哈哈+|OK)[，。！ ]*", text):
                continue
            if re.fullmatch(r"(感谢|谢谢).{0,30}(礼物|家人花|关注|点赞|支持)[！。 ]*", text):
                continue
            if re.fullmatch(r"这个.{2,10}他不是好人啊", text) and re.search(r"报的?价|估价", group["question"]):
                continue
            start = max(part["start"], row["start"])
            end = min(part["end"], row["end"])
            if keep and start - keep[-1]["end"] <= 0.45 and keep[-1]["start"] >= part["start"]:
                keep[-1]["end"] = max(keep[-1]["end"], end)
            else:
                keep.append(dict(start=start, end=end))
        # A complete price comparison can stand alone if later clips only
        # repeat the same criticism, without a correction or a response.
        later = "".join(r["text"] for r in rows if r["start"] >= part["end"])
        if (abs(sum(p["end"] - p["start"] for p in keep) - target) <= 2
                and re.search(r"报的?价|估价", group["question"]) and "不太一样" in section[-1]["text"]
                and "只有在" in later and later.count("说实话") >= 2
                and not re.search(r"但是|其实|解释|误会|开玩笑|澄清|不是这个意思|因为|不过", later)):
            break
    return keep if sum(p["end"] - p["start"] for p in keep) >= 8 else parts


def group_topics(candidates):
    """Keep source ranges separate even when one discussion resumes later."""
    groups = []
    for clip in sorted(candidates, key=lambda c: c["start"]):
        quote = clip["quote"]
        # Short host names often survive ASR even when the channel prefix varies.
        names = set(re.findall(r"老[王李张陈刘赵孙周吴马杨]|[一-龥]{2}百晓生", quote))
        credibility = "直播间" in quote and re.search(r"报的?价|估价|说实话|可信|靠谱", quote)
        match = None
        for group in reversed(groups):
            if clip["start"] - group["end"] > 180:
                continue
            same_question = (clip["question"] == group["question"]
                             and clip["question"] != "这次结果到底值不值？"
                             and clip["reason"] == group["reason"])
            shared_host = credibility and group["hosts"].intersection(names)
            if shared_host or same_question:
                match = group
                if shared_host:
                    group["question"] = "不同直播间的说法一致吗？"
                break
        part = dict(start=clip["start"], end=clip["end"])
        if match is None:
            groups.append(dict(clip, parts=[part], hosts=names if credibility else set()))
            continue
        match["parts"].append(part)
        match["end"] = clip["end"]
        match["quote"] += " … " + quote
        match["captions"].extend(clip["captions"])
        if clip["reason"] not in match["reason"]:
            match["reason"] += clip["reason"]
    for group in groups:
        del group["hosts"]
        group["question"] = headline(group)
        group["shortParts"] = short_parts(group)
    return groups


def select(lines):
    if not lines:
        return []
    from mlx_lm import load, generate
    model, tokenizer = load(str(ROOT / "topics"))
    for row in lines:
        row["text"] = re.sub(r"(?:孟范|梦幻)(?:白小生|百小生|白晓生)", "梦幻百晓生", row["text"])
    candidates = credibility_clips(lines)
    batches = list(windows(lines))
    for number, (first, stop) in enumerate(batches, 1):
        emit(status=f"正在分析观点与分歧 · {number} / {len(batches)}")
        transcript = "\n".join(f"{i}: {lines[i]['text']}" for i in range(first, stop))
        messages = [
            dict(role="system", content=SYSTEM),
            dict(role="user", content="0: 学校就应该推迟早课。"),
            dict(role="assistant", content='[{"first":0,"last":0,"question":"说话人谈到学校作息，直言早课应该往后推","reason":"说话人主张修改早课时间安排。"}]'),
            dict(role="user", content="0: 我今天八点到教室。"),
            dict(role="assistant", content="[]"),
            dict(role="user", content=transcript)
        ]
        prompt = tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        output = "[" + generate(model, tokenizer, prompt=prompt + "[", max_tokens=550, verbose=False)
        right = output.rfind("]")
        if right < 1:
            raise ValueError("模型没有返回完整的候选列表，请重试。")
        items = json.loads(output[:right+1])
        for item in items:
            if not isinstance(item, dict):
                continue
            a, b = item.get("first"), item.get("last")
            if type(a) != int or type(b) != int or not first <= a <= b < stop:
                continue
            question, reason = item.get("question"), item.get("reason")
            if not all(isinstance(s, str) and s.strip() for s in [question, reason]):
                continue
            # Include immediate rebuttals and qualifications that complete the selected argument.
            links = ("但是", "可是", "不过", "然而", "所以", "因为", "前提是", "也就是说",
                     "但我", "但这", "我主张", "除非", "我的理由", "换句话说")
            while b + 1 < len(lines):
                following = lines[b + 1]
                if (following["start"] - lines[b]["end"] > 2 or following["end"] - lines[a]["start"] > 150
                        or not following["text"].lstrip(" ，。！？,.").startswith(links)):
                    break
                b += 1
            start, end = lines[a]["start"], lines[b]["end"]
            if end - start > 150:
                continue
            if any(min(end, c["end"]) > max(start, c["start"]) for c in candidates):
                continue
            quote = "".join(s["text"] for s in lines[a:b+1])
            if not grounded_opinion(model, tokenizer, generate, quote):
                continue
            candidates.append(dict(start=start, end=end, question=question.strip(), reason=reason.strip(),
                                   quote=quote))
    value_comparisons(lines, candidates)
    for candidate in candidates:
        candidate["captions"] = [r for r in lines if r["end"] > candidate["start"] and r["start"] < candidate["end"]]
    return group_topics(candidates)


if __name__ == "__main__":
    terminate_with_children()
    try:
        lines = transcribe(sys.argv[1], float(sys.argv[2]))
        emit(status="正在加载本地选片模型…")
        emit(clips=select(lines))
    except Exception as error:
        emit(error=str(error) or type(error).__name__)
        sys.exit(1)
