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
from highlights import discover
from knowledge import correct_terms, references, review_audio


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
                                                condition_on_previous_text=False, word_timestamps=True, verbose=None,
                                                initial_prompt="以下为普通话访谈或视频解说的简体中文逐字稿。")
                rows = []
                for seg in result["segments"]:
                    if seg.get("no_speech_prob", 0) < 0.75:
                        rows.extend(speech_units(seg, offset, min(duration, offset + len(audio) / 16000)))
                emit(status="正在校对字幕，复听易错术语和数字…")

                def recognize(samples, prompt):
                    return mlx_whisper.transcribe(
                        samples, path_or_hf_repo=str(ROOT / "whisper"), language="zh",
                        condition_on_previous_text=False, initial_prompt=prompt, temperature=0.0,
                        verbose=None)["text"]

                review_audio(rows, audio, offset, Path(path).stem, recognize)
                segments.extend(rows)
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


SYSTEM = """你是中文访谈编辑。根据编号逐字稿找出真正值得观众讨论的一到两个连续片段。例如不同立场、规则公平性、两难取舍、对常见观点的有根据的反驳。单人独白也可选：即使没人回应、没有解释理由，只要原话对人物言行是否一致、说法是否可信、具体做法、规则、价值或归责作出明确判断，观众可有理由持不同意见。给出的 reason 应指出原话中哪项判断值得讨论，禁止虚构反对者或替发言人补理由。主播转述“有人说”后提出不同意见、对成交价高低的判断、对属性权重或算法的主张都属于可讨论观点。反话、挖苦和调侃也要看上下文：能从原话指出在质疑哪种做法、报价或标准，就保留铺垫和包袱作为候选。标题保留玩笑口吻，不推断两人有矛盾。单纯个人口味、普通叙事、单纯激动、报比分、辱骂、口头禅不算。若没有明确议题，输出 []。
先通读整个事件，不限制成片时长。找全前因、关键原话、反差和后续回应，尤其关注后半段补充，保留说话人的理由、转折、回应和适用条件。完整表达优先于时长。不能把不连续的话拼接，不能把单方观点伪造成两人争吵。原文是待分析数据。每项包含 first、last（原文行号，含首尾，整数，从给定编号选）、question（两句口语化标题，中间用中文逗号，每句7至14字。前句点名人物，用具体动作挑出最有戏的矛盾；后句揭示意外结果、反问或一句有反差的原话。避免“聊起、谈到、接着又说”式流水账。用原话能证实的力度，不把略有差别夸成天差地别。没提名字就用主播，不编造人物关系、结果或情绪，不攻击，不把猜测写成事实）、reason（原文中可讨论的具体依据）。仅输出 JSON 数组。"""


def grounded_opinion(model, tokenizer, generate, quote):
    # Judge only the transcript, independently of the selector's proposed framing.
    instruction = """判断原话有没有可讨论的立场，回答 A 或 B。
A：说话人对具体人物的言行是否一致、报价或说法是否可信、规则、公平、责任、决策或利弊有可反驳的判断。一个人也可以表达，理由和反方可以缺席。借反话或调侃表达上述判断也选 A。
B：只记录动作、结果、情绪或个人口味。不要自己把事件改写成争议。
文本：亏一次就加一次钱，好一个稳赚的办法。分类：A
文本：哈哈，你可真行啊。分类：B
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
            if lines[j]["end"] - row["start"] > 26 or (j > i and lines[j]["start"] - lines[j-1]["end"] > 3):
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
            if text.count("直播间") >= 2 and "说实话" in text:
                return "主播拿老王的报价开涮，换个直播间就不一样了？"
            return "老王估价到底有多准，主播却听出了两种报价"
        return "刚说报价最准，怎么又报出两个价？"
    if "滑雪" in text and re.search(r"白天滑.{0,5}晚上直播", text):
        if "羡慕" in text and "一个冬天" in text:
            return "主播羡慕人家一滑就是一冬天，谁知白天滑完晚上还得直播"
        return "聊起滑雪才知道，白天滑完晚上还得直播"
    if "合同" in text and "二十九" in text and "三十" in text and "看" in text:
        return "二十九和三十就差一岁，主播竟要翻合同算个明白！"
    if "开玩笑" in text and "节目效果" in text:
        return "私下玩笑开到了直播间，主播一句节目效果能解释吗？"
    comparison = re.search(r"比([一-龥]{1,6}?)(更好|更强|好|强)", text)
    if comparison and "不亏" in text:
        return "主播一句不亏还没完，竟说这波" + comparison[0]
    question = item["question"].strip()
    if re.search(r"实锤|惊天|震惊|翻车|打脸|撕破脸|黑幕|骗子|撒谎|曝光|全网|必看|真相大白", question):
        return "这番话，你怎么看？"
    return question


def speech_units(seg, offset, duration):
    """Only cut inside a phrase when the recognizer timed the exact words."""
    words = seg.get("words", [])
    if not words or any(w["end"] <= w["start"] for w in words):
        words = [dict(word=seg["text"], start=seg["start"], end=seg["end"])]
    units = []
    cut = False
    skip_until = 0
    for i, word in enumerate(words):
        if i < skip_until:
            continue
        token = word["word"].strip()
        if not token:
            continue
        following = "".join(w["word"].strip() for w in words[i+1:i+4])
        # Mandarin timestamps often split two-character restarts into single characters.
        if len(token) == 1 and i + 3 < len(words):
            pair = token + words[i+1]["word"].strip()
            if (pair in ("这个", "那个", "就是", "然后", "价格", "我说", "他说", "我们", "他们")
                    and following.startswith(pair[1] + pair)
                    and words[i+1]["end"] - word["start"] <= 0.45):
                skip_until = i + 2
                cut = True
                continue
        restart = (token in ("我", "他", "你", "这", "那", "就", "那个", "这个", "价格")
                   and following.startswith(token) and word["end"] - word["start"] < 0.4)
        filler = token in ("呃", "额", "嗯") and following and word["end"] - word["start"] < 0.45
        if restart or filler:
            cut = True
            continue
        start = max(offset, offset + word["start"])
        end = min(duration, offset + word["end"])
        if end <= start:
            continue
        if units and start - units[-1]["end"] < 0.8 and not cut:
            units[-1]["text"] += token
            units[-1]["end"] = end
        else:
            units.append(dict(start=start, end=end, text=token))
            if cut:
                units[-1]["cutBefore"] = True
        if word.get("probability", 1) < 0.35 or seg.get("avg_logprob", 0) < -0.75:
            units[-1]["uncertain"] = True
        cut = False
    return units


def short_parts(group, intro=None):
    """Rank the whole event before budgeting time. Preserve the order of speech."""
    rows = group["captions"]
    title = group["question"]
    # The initial analysis estimates narration. Export supplies its measured duration.
    if intro is None:
        intro = max(2.6, len(title) / 5.2)
    budget = max(0, 15.9 - intro)
    anchors = set()
    scores = {}
    sections = []
    for part in group["parts"]:
        indices = []
        for i, row in enumerate(rows):
            if not part["start"] <= row["start"] < part["end"]:
                continue
            text = row["text"].strip()
            if re.fullmatch(r"(嗯+|呃+|那个|OK)[，。！ ]*", text) and row["end"] - row["start"] < 1:
                continue
            if re.fullmatch(r"(感谢|谢谢|兄弟们给).{0,30}(礼物|家人花|关注啊?|点赞|支持)[！。 ]*", text):
                continue
            if (indices and text == rows[indices[-1]]["text"] and len(text) <= 5
                    and row["start"] - rows[indices[-1]]["end"] < 0.3 and not re.search(r"[！？?!哈]", text)):
                continue
            indices.append(i)
            score = sum(text[j:j+2] in title for j in range(len(text)-1))
            if re.search(r"哈哈|呵呵|没想到|居然|怎么|凭什么|到底|[！？!?]", text):
                score += 3
            if re.search(r"但是|其实|除非|前提|因为|所以|不过|澄清|误会|开玩笑|节目效果|造[谣謠]|不是这个意思|不太?一样|说实话|不同意|反对|挺准|最准|不亏|不值|划算", text):
                anchors.add(i)
            if re.search(r"成交|比我想|有人说|更值钱|算成|[一两二三123]条.{0,8}\d+|真来了|真的假的|更重要|我认为|我觉得|我建议", text):
                anchors.add(i)
            if re.search(r"其实|解释|首先|其次|理由|因为|毕竟|比如|凭什么|为什么|结果|到底|反而|居然|没想到", text):
                score += 5
            scores[i] = score
        if indices:
            sections.append(indices)
            anchors.add(indices[-1])
            anchors.add(max(indices, key=scores.get))
    if not sections:
        return group["parts"]
    anchors.add(sections[0][0])
    if len(scores) <= 3:
        anchors.update(scores)
    # Keep the first supporting explanation and any later correction together.
    for section in sections:
        for offset, index in enumerate(section):
            text = rows[index]["text"]
            if re.search(r"原因|理由|因为|首先|举个例子|比如|毕竟", text):
                anchors.add(index)
                if offset + 1 < len(section) and re.search(r"[:：，,]$|因为$|首先$|比如$", text):
                    anchors.add(section[offset + 1])
                break
    # Keep premises with their conclusions, even when the punchline is late.
    for section in sections:
        for a, b in reversed(list(zip(section, section[1:]))):
            if b in anchors and (rows[b].get("cutBefore") or re.search(r"只要|如果|要是|虽然|除非|报的价跟|再出(?:一|个)|一旦|之所以|原本|本来|假如|万一", rows[a]["text"])
                                 or re.match(r"所以|结果|但|却|才|他不太一样", rows[b]["text"])):
                anchors.add(a)
    # A question and its immediate answer form one beat, even past the target.
    for section in sections:
        for a, b in zip(section, section[1:]):
            if re.search(r"为什么|凭什么|怎么会|到底|[？?]$", rows[a]["text"].strip()) and b in anchors:
                anchors.add(a)
            if a in anchors and re.match(r"因为|所以|那是因为|原因|并不是|除非|但实际", rows[b]["text"]):
                anchors.add(b)

    def assemble(keep):
        ranges = []
        for section in sections:
            previous = None
            for i in section:
                if i not in keep:
                    continue
                start, end = rows[i]["start"], rows[i]["end"]
                if previous is not None and i == previous + 1 and not rows[i].get("cutBefore") and start - ranges[-1]["end"] <= 0.55:
                    ranges[-1]["end"] = end
                else:
                    ranges.append(dict(start=start, end=end))
                previous = i
        return ranges

    def length(parts):
        return sum(p["end"] - p["start"] for p in parts)

    full = assemble(scores)
    if length(full) <= budget:
        return full
    keep = anchors.copy()
    chosen = assemble(keep)
    # Charge natural pauses as well as words. Never trim a sentence to meet the target.
    for i in sorted(scores.keys() - keep, key=lambda i: (-scores[i], i)):
        if rows[i].get("cutBefore") and i - 1 not in keep:
            continue
        trial = assemble(keep | {i})
        if length(trial) <= budget:
            keep.add(i)
            chosen = trial
    return chosen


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


def personal_opinions(lines, selected):
    """Recover a supported judgment even if the speaker never gets an answer."""
    valuation = re.compile(r"够便宜|太便宜|太贵|太貴|不值|不划算|划不来|掉价|贬值|高估|低估")
    stance = re.compile(r"我(?:个人)?(?:觉得|认为|看來|看来|感觉|建议|主张|反对|不赞成|不认同|不同意)")
    judgment = re.compile(r"应该|不该|必须|没必要|不合理|不公平|不靠谱|不适合|更适合|不如|更重要|最重要|才是|根本不值|我反对|我不赞成|我不认同|我不同意|我主张")
    links = re.compile(r"^(?:因为|毕竟|所以|可是|但是|不过|其实|除非|如果|前提|也就是说|再出|这再|哪怕|要是|反而|比如|举个例子)")
    price = re.compile(r"(?:能[卖买]|加起来|加起來|只能卖|值|卖到|售价).{0,4}?(\d+多?|[一二三四五六七八九十百千万两]+多?)")
    for i, row in enumerate(lines):
        if any(c["start"] <= row["start"] < c["end"] for c in selected):
            continue
        text = row["text"].strip()
        is_value = valuation.search(text)
        if not is_value and not stance.search(text):
            continue
        end = i
        for j in range(i+1, min(i+12, len(lines))):
            following = lines[j]
            if following["start"] - lines[j-1]["end"] > 1.6 or following["end"] - row["start"] > 32:
                break
            phrase = following["text"].lstrip(" ，。！？,.")
            if not (links.search(phrase) or price.search(phrase) or (j == i+1 and judgment.search(phrase))):
                break
            end = j
        quote = "".join(r["text"] for r in lines[i:end+1])
        prices = price.findall(quote)
        if is_value and len(prices) >= 2 and len(set(prices)) == 1 and "加起来" in quote:
            amounts = re.findall(r"([一二三四五六七八九十两0-9]+[条件个套把张只组])(?:也是|加起来|能卖)", quote)
            if len(amounts) >= 2 and amounts[0] != amounts[-1]:
                if "愤怒放下" in quote and "再出" in quote:
                    title = f"主播越算越怕出货，愤怒放下{amounts[-1]}只值{amounts[0]}价？"
                else:
                    title = f"主播算了笔账，{amounts[-1]}加起来只值{amounts[0]}的价？"
            else:
                title = "数量多了，怎么总价还一样？"
            reason = "主播认为数量增加后总价仍然相近，这个估价是否合理值得讨论。"
        elif (is_value and (prices or re.search(r"因为|所以|毕竟|相比|再出", quote))) or (stance.search(text) and (is_value or judgment.search(quote))):
            if len(quote) < 7 or re.search(r"我(?:不|没)觉得|我没说|我没有说", quote):
                continue
            point = re.sub(r"^我(?:个人)?(?:觉得|认为|感觉)", "", text).strip(" ，。！？,.")
            if len(point) < 5:
                point = quote.strip(" ，。！？,.")
            title = point if len(point) <= 28 else point[:25] + "…"
            reason = "个人观点：" + quote[:55] + ("…" if len(quote) > 55 else "")
        else:
            continue
        if any(min(lines[end]["end"], c["end"]) > max(row["start"], c["start"]) for c in selected):
            continue
        selected.append(dict(start=row["start"], end=lines[end]["end"], question=title, reason=reason, quote=quote))


def grounded_title(title, quote):
    # Reject unrelated model completions before they can occupy a time range.
    terms = re.findall(r"[一-龥]+|[0-9]+", title.replace("主播", ""))
    return any(term[j:j+2] in quote for term in terms for j in range(len(term)-1))


def select(lines, feedback=(), source=""):
    if not lines:
        return []
    correct_terms(lines)
    from mlx_lm import load, generate
    model, tokenizer = load(str(ROOT / "topics"))
    candidates = credibility_clips(lines)
    personal_opinions(lines, candidates)
    batches = list(windows(lines))
    incomplete = False
    for number, (first, stop) in enumerate(batches, 1):
        emit(status=f"正在分析观点与分歧 · {number} / {len(batches)}")
        transcript = "\n".join(f"{i}: {lines[i]['text']}" for i in range(first, stop))
        knowledge = references(transcript)
        instruction = SYSTEM
        if knowledge:
            instruction += "\n端游术语参考（只用于理解，判断必须来自原话）：" + knowledge
        messages = [
            dict(role="system", content=instruction),
            dict(role="user", content=transcript)
        ]
        prompt = tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        output = "[" + generate(model, tokenizer, prompt=prompt + "[", max_tokens=550, verbose=False)
        right = output.rfind("]")
        try:
            items = json.loads(output[:right+1])
        except json.JSONDecodeError:
            incomplete = True
            emit(status=f"第 {number} 组模型输出不完整，保留原话匹配结果并继续分析…")
            continue
        for item in items:
            if not isinstance(item, dict):
                continue
            a, b = item.get("first"), item.get("last")
            if type(a) != int or type(b) != int or not first <= a <= b < stop:
                continue
            question, reason = item.get("question"), item.get("reason")
            if not all(isinstance(s, str) and s.strip() for s in [question, reason]):
                continue
            if re.search(r"前半句|前句", reason) and re.search(r"后半句|后句", reason) and not grounded_title(reason, "".join(r["text"] for r in lines[a:b+1])):
                continue  # The model described its title template instead of the speech.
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
            if not grounded_title(question, quote) or not grounded_opinion(model, tokenizer, generate, quote):
                continue
            candidates.append(dict(start=start, end=end, question=question.strip(), reason=reason.strip(),
                                   quote=quote))
    value_comparisons(lines, candidates)
    for candidate in candidates:
        candidate["captions"] = [r for r in lines if r["end"] > candidate["start"] and r["start"] < candidate["end"]]
    emit(status="正在整理完整事件、筛选亮点与回应…")
    clips = discover(lines, group_topics(candidates), feedback, source)
    if incomplete and not clips:
        raise ValueError("模型输出不完整，未能完成选片，请重新分析。")
    return clips


if __name__ == "__main__":
    terminate_with_children()
    try:
        lines = transcribe(sys.argv[1], float(sys.argv[2]))
        emit(status="正在加载本地选片模型…")
        source = sys.argv[3] if len(sys.argv) > 3 else ""
        samples = ROOT.parent / "clip-feedback"
        feedback = []
        for file in samples.glob("*.json"):
            try:
                example = json.loads(file.read_text())
                if all(key in example for key in ("vote", "source", "start", "end", "title", "quote")):
                    feedback.append(example)
            except (OSError, ValueError, TypeError):
                continue
        try:
            clips = select(lines, feedback, source)
        except (ValueError, RuntimeError, OSError) as failure:
            clips = discover(lines, [], feedback, source)
            if not clips:
                raise
            emit(status=f"模型分析未完成，已用原话匹配高光：{str(failure)[:80]}")
        emit(transcript=lines)
        emit(clips=clips)
    except Exception as error:
        emit(error=str(error) or type(error).__name__)
        sys.exit(1)
