"""Transcript evidence and local, example-based ranking for clip discovery."""
from collections import Counter
from knowledge import TOPICS
import math
import re

PRICE = re.compile(r"(?:成交价?|卖了|卖到|报价|估价)(?:是|了|才|只要|就|为|到|了个|大概|价)?[，,:： ]*(\d+(?:\.\d+)?[万亿千块元]?)|(\d+(?:\.\d+)?[万亿千块元]?)(?:就|才|直接)?成交")
EXPECTATION = re.compile(r"比(?:我|大家|你|我们)?(?:原来|之前)?(?:想的|预期的?|想象中?的?|估的)(?:还要|还|要|更)?(低|高|贵|便宜)|(?:低于|高于|超出)(?:我的?)?预期")
DOUBT = re.compile(r"(?:有人|都|他们|弹幕|网友|你们)(?:觉得|说|认为|嫌).{0,20}(?:不好|不太好|不值|不行|一般|没用|差|太贵|不合理|不对)")
REPLY = re.compile(r"更值钱|很值钱|白送|送你|反而|不同意|并不|实际上|其实|我不认同|怎么会|恰恰|不这么看")
GEAR = re.compile(r"无级别|愤怒腰带|双蓝字|镇服之宝|神器|神装|极品|神兽|稀有|特技装备")
REACTION = re.compile(r"真的假的|真来了|没想到|不敢相信|居然出了|太离谱了|怎么可能|出货了|血赚|破纪录|太夸张了|我的天[啊呐哪]")
METHOD = re.compile(r"算成|按.{1,8}算|折算|换算|系数|权重|收益率|性价比")
VALUE = re.compile(r"成交|报价|估价|值钱|价钱|价格|划算|不值|便宜|太贵|贬值")
RATING = re.compile(r"我(?:个人)?(?:觉得|认为|建议|感觉|看来)|在我看来|依我看|我不同意|我反对|我不认同|我主张|我敢说")
JUDGMENT = re.compile(r"更好|更强|都不如|不如|不该|应该|不值得|没必要|有问题|不公平|不靠谱|更合适|不合理|最重要|不能只|更划算|没用|太贵|太低|高估|低估|不适合|才是")


def candidate(rows, category, title, reason, cuts=None):
    ranges = [dict(start=rows[0]["start"], end=rows[-1]["end"])]
    return dict(start=rows[0]["start"], end=rows[-1]["end"], captions=rows, parts=ranges,
                quote="".join(r["text"] for r in rows), category=category,
                question=title, reason=reason, shortParts=cuts or ranges)


def ranges(rows):
    result = []
    for row in rows:
        if result and row["start"] - result[-1]["end"] <= 0.5:
            result[-1]["end"] = row["end"]
        else:
            result.append(dict(start=row["start"], end=row["end"]))
    return result


def nearby(lines, index, seconds):
    result = []
    for row in lines[index:]:
        if row["end"] - lines[index]["start"] > seconds and result:
            break
        if result and row["start"] - result[-1]["end"] > 4:
            break
        result.append(row)
    return result


def overlap(a, b):
    common = max(0, min(a["end"], b["end"]) - max(a["start"], b["start"]))
    return common / max(0.01, min(a["end"]-a["start"], b["end"]-b["start"]))


RANKED_GEAR = re.compile(r"(?:无级别|神器|神装|特技|腰带|头盔|项链|武器|铠甲|衣服)")
RANK = re.compile(r"([一二三四五六七八九十\d]+大(?:神器|神装|镇服之宝))之一")
LEVEL = re.compile(r"(\d+)(段|锻|级|孔|星)")
DIFFERENCE = re.compile(r"(多|少|增加|减少|提升|降低)了?(\d+点?(?:防御|伤害|速度|攻击|魔力|气血|属性|法伤|耐力))")


def comparisons(lines):
    """Match both alternatives and the stated effect, even across ASR boundaries."""
    for i, row in enumerate(lines):
        if not LEVEL.search(row["text"]):
            continue
        context = nearby(lines, i, 9)[:4]
        text = ""
        for j, part in enumerate(context):
            text += part["text"]
            effect = DIFFERENCE.search(text)
            if not effect:
                continue
            levels = LEVEL.findall(text[:effect.start()])
            if len(levels) < 2:
                break
            (a, unit), (b, other) = levels[-2:]
            if unit != other or a == b or not re.search(r"别人|咱们|相比|对比|换成|就用|比起|从\d+", text):
                break
            first = i
            for k in range(i-1, max(-1, i-5), -1):
                if lines[k+1]["start"] - lines[k]["end"] > 2 or part["end"] - lines[k]["start"] > 15:
                    break
                if RANKED_GEAR.search(lines[k]["text"]):
                    first = k
                    break
            last = i + j + 1
            if last < len(lines) and lines[last]["start"] - part["end"] < 1.5 and re.search(
                    r"情况下|前提|除非|只有|如果", lines[last]["text"]):
                last += 1
            title = f"{a}{unit}和{b}{unit}差在哪？{effect[0]}"
            yield candidate(lines[first:last], "专业见解", title, "原话比较了两种配置，给出了具体属性差距。")
            break


def revised_estimates(lines):
    """Link a retracted valuation to its original claim and the later estimate."""
    unit = r"(?:[一两三四五六七八九十\d]+(?:台|辆|套|万|亿))"
    for i, row in enumerate(lines):
        denied = re.search(r"(?:没(?:有)?|并未)(?:损失|亏了?|少赚)(?:了)?(" + unit + r"[\u4e00-\u9fff]{0,5})", row["text"])
        if not denied or i + 1 >= len(lines):
            continue
        previous = denied[1].rstrip("了啊吧呢")
        original = next((j for j in range(i-1, -1, -1)
                         if row["start"] - lines[j]["end"] <= 55 and previous in lines[j]["text"]
                         and re.search(r"失去|损失|少赚|亏", lines[j]["text"])), None)
        if original is None:
            continue
        for last in range(i+1, min(len(lines), i+4)):
            if lines[last]["end"] - row["end"] > 8:
                break
            revised = re.search(r"(?:可能|实际|最多|顶多|应该|估计).{0,8}?(?:是|亏|损失|少赚)(?:的?是|了)?(" +
                                unit + r"[\u4e00-\u9fff]{0,5})", lines[last]["text"])
            if not revised:
                continue
            updated = revised[1].rstrip("了啊吧呢")
            if updated == previous:
                break
            start = original
            if start and lines[start]["start"] - lines[start-1]["end"] < 1.5 and RANKED_GEAR.search(lines[start-1]["text"]):
                start -= 1
            question = f"先说损失{previous}，怎么算完又成了{updated}？"
            yield candidate(lines[start:last+1], "价格反差", question,
                            "说话人先估算损失，随后否定原估计并给出新的比喻，可以讨论他的计算前提。")
            break


def find_highlights(lines):
    found = list(comparisons(lines)) + list(revised_estimates(lines))
    for i, row in enumerate(lines):
        text = row["text"]
        if re.search(r"对个毛|怎么可能|怎么行|不对吧|那不就|不同意", text):
            # A quoted strategy and a cost objection may occupy several ASR rows.
            past = [r for r in lines[max(0, i-5):i] if row["start"] - r["start"] < 13]
            advice = next((j for j,r in enumerate(past) if re.search(r"就一直|就继续|一直.{1,8}直到|应该一直", r["text"])), None)
            if advice is not None and re.search(r"亏|赔|成本|烧钱|花钱|钱.{0,4}没", text):
                context = past[advice:] + [row]
                if i+1 < len(lines) and lines[i+1]["start"] - row["end"] < 2 and re.search(
                        r"不是白|成本|因为|要花|得花", lines[i+1]["text"]):
                    context.append(lines[i+1])
                subject = past[advice]["text"].strip("，。！？ ")
                found.append(candidate(context, "观点交锋", f"{subject[:24]}，成本怎么算？",
                                       "前面提出持续投入的做法，后面以成本和亏损风险反驳。"))
        skill = next((name for name in TOPICS["装备特技"] if name in text), None)
        if skill:
            context = [r for r in lines[max(0,i-3):i+1] if row["end"] - r["start"] <= 14]
            quote = "".join(r["text"] for r in context)
            if "简易" in quote and "双蓝字" in quote and re.search(r"出了|白送|开出|鉴定出", quote) and not re.search(
                    r"要是|如果|会不会|是不是|能不能", quote):
                first = next((j for j, part in enumerate(context) if "双蓝字" in part["text"] or "简易" in part["text"]), 0)
                found.append(candidate(context[first:], "装备高光", f"简易加{skill}，主播怎么评价这次出货？",
                                       "主播回顾鉴定结果，说出了特效与特技组合。"))
        if re.search(r"影[响響].{0,20}(?:价格|價格|行情|身价|身價)", text) and re.search(r"出[了货貨]|又出|再出", text):
            first = i-1 if i and row["start"] - lines[i-1]["end"] < 1.5 and re.search(r"不[应應][该該]|不[该該]", lines[i-1]["text"]) else i
            end = i+1
            if end < len(lines) and lines[end]["start"] - row["end"] < 1.5 and re.search(r"扔|别出|別出",lines[end]["text"]):
                end += 1
            category = "调侃争议" if end > i+1 else "个人观点"
            found.append(candidate(lines[first:end], category, "又出了同款，原来那件就要掉价？",
                                   "说话人把新出货与自己装备的估价联系起来，可以讨论这个判断。"))
        if re.search(r"(?:报|報|说|說|喊)(?:得|的)?高一[点點些]", text):
            context = nearby(lines, i, 9)[:2]
            if re.search(r"往外[卖賣]|转[卖手]|轉[賣手]|好[卖賣]|出手", "".join(r["text"] for r in context)):
                first = i-1 if i and row["start"] - lines[i-1]["end"] < 2 and re.search(r"报价|報價|价格|價格",lines[i-1]["text"]) else i
                found.append(candidate(lines[first:i+len(context)], "讨论观点", "报价说高一点，转手就好卖吗？",
                                       "原话把公开报价与之后转卖联系起来，适合讨论报价的参考价值。"))
        rank = RANK.search(text)
        if rank and RANKED_GEAR.search(text[:rank.start()]):
            point = re.sub(r"^(?:给大家说一下|兄弟们|我跟你们说)", "", text).strip("。，, ")
            found.append(candidate([row], "装备高光", point[:30],
                                   "说话人把具体装备列入榜单，可以讨论它是否配得上这个排名。"))
        if RATING.search(text) and re.search(r"都不出|都打不过|都不如|还不如|连.{1,10}都没", text):
            first = i-1 if i and row["start"] - lines[i-1]["end"] < 1.5 else i
            found.append(candidate(lines[first:i+1], "个人点评", text.strip("。，, ")[:30],
                                   "说话人用夸张的对比表达看法，保留前一句交代点评对象。"))
        if DOUBT.search(text):
            context = nearby(lines, i, 38)
            rebuttal = [r for r in context[1:6] if REPLY.search(r["text"])]
            if rebuttal:
                last = context.index(rebuttal[-1])
                pivot = next((j for j in range(last+1, len(context)) if EXPECTATION.search(context[j]["text"])), None)
                evidence = context[:last+1]
                title = "有人提出质疑，主播为什么有不同看法？"
                reason = "有人提出异议，随后说话人给出了不同的判断和理由。"
                if pivot is not None:
                    tail = context[pivot:pivot+2]
                    price = PRICE.search("".join(r["text"] for r in tail))
                    if not price:
                        tail = tail[:1]
                    evidence += tail
                    last = pivot + len(tail) - 1
                    reason = "先回应质疑并解释价值，再把成交结果与自己的预期作比较。"
                    if price and "双加" in text and "衣服" in "".join(r["text"] for r in rebuttal) and "低" in tail[0]["text"]:
                        title = f"双加衣服卖了{price[1] or price[2]}，主播还嫌低？"
                found.append(candidate(context[:last+1], "观点交锋", title, reason, ranges(evidence)))
        if METHOD.search(text) and re.search(r"\d", text):
            context = nearby(lines, i, 12)
            if len(context) >= 2 and re.search(r"算|属性|系数|权重", context[1]["text"]):
                if not any(c["category"] == "专业见解" and row["start"] < c["end"] for c in found):
                    numbers = list(dict.fromkeys(re.findall(r"\d+(?:\.\d+)?", "".join(r["text"] for r in context[:3]))))
                    title = "这笔账怎么算，主播给出了自己的算法"
                    if len(numbers) >= 2 and "魔力" in text and "别的属性" in context[1]["text"]:
                        title = f"魔力只算{numbers[0]}，别的属性却算{numbers[1]}？"
                    found.append(candidate(context, "专业见解", title, "对比不同属性或指标的折算方法，观众可以讨论计算依据。"))
        if EXPECTATION.search(text) and VALUE.search("".join(r["text"] for r in lines[max(0,i-2):i+2])):
            context = nearby(lines, i, 9)
            if len(context) > 1 and PRICE.search(context[1]["text"]):
                context = context[:2]
            else:
                context = context[:1]
            if not any(c["category"] == "观点交锋" and c["start"] <= row["start"] < c["end"] for c in found):
                found.append(candidate(context, "价格反差", text.strip("。，, "), "说话人明确比较了实际价格和原来的预期。"))
        if GEAR.search(text):
            context = nearby(lines, i, 10)
            gear = re.search(r"无级别(?:愤怒)?腰带|无级别[^，。 ,]{0,5}衣服|神兽|双蓝字|极品[^，。 ,]{0,4}装备", text)
            price = PRICE.search("".join(r["text"] for r in context))
            if gear and price and not EXPECTATION.search(text):
                last = next((k for k,r in enumerate(context) if PRICE.search(r["text"])), len(context)-1)
                found.append(candidate(context[:last+1], "装备高光", f"{gear[0]}成交{price[1] or price[2]}，你觉得值吗？",
                                       "原话同时给出了装备特点和成交数字，适合作为估价话题。"))
            elif re.search(r"刚出|鉴定出|炸出|开出|全服首", text) and not re.search(r"谁有图|听说|能不能|如果|要是|是不是|会不会|希望|求求", text):
                found.append(candidate(context[:3], "装备高光", text.strip("。，, ")[:28], "这里介绍了稀有装备或出货结果。"))
            elif re.search(r"第[一二三四五六七八九十0-9]+大神器", text):
                rank = re.search(r"第[一二三四五六七八九十0-9]+大神器", text)[0]
                found.append(candidate(context[:3], "装备高光", f"主播口中的{rank}，到底有多强？",
                                       "说话人给装备排了名次，适合讨论排名依据。"))
        if REACTION.search(text) and not re.search(r"感谢|谢谢|关注|礼物|抽奖", text):
            first = i-1 if i and row["start"] - lines[i-1]["end"] < 1.5 else i
            context = nearby(lines, first, 11)
            if row not in context:
                context = [row]
            found.append(candidate(context, "主播反应", text.strip("。，, "), "惊讶、意外或出货反应，保留前后发生的事情。"))
        if RATING.search(text) and not re.search(r"我没说|我不觉得|我没有说", text):
            context = nearby(lines, i, 13)
            point = text
            if not JUDGMENT.search(point) and len(context) > 1 and context[1]["start"] - row["end"] < 1.5:
                point += context[1]["text"]
            if JUDGMENT.search(point) and not re.search(r"我没说|我不觉得|我没有说", point):
                found.append(candidate(context, "个人观点", point.strip("。，, ")[:30],
                                       "说话人对做法、价值或取舍表达了明确评价。"))
    return found


def features(text):
    clean = re.sub(r"\d+(?:\.\d+)?", "#", re.sub(r"[^一-龥0-9.]", "", text))
    tokens = Counter(clean[i:i+2] for i in range(len(clean)-1))
    for key, pattern in enumerate([VALUE, EXPECTATION, GEAR, DOUBT, REPLY, METHOD, REACTION, RATING, JUDGMENT]):
        if pattern.search(text):
            tokens[key] = 2
    norm = math.sqrt(sum(v*v for v in tokens.values())) or 1
    return {k: v/norm for k,v in tokens.items()}


def preference(text, examples):
    tokens = features(text)
    votes = []
    for sample, decision in examples:
        similarity = sum(value * tokens.get(key, 0) for key, value in sample.items())
        if similarity >= 0.28:
            votes.append((similarity, decision))
    votes.sort(key=lambda pair: pair[0], reverse=True)
    return sum(weight**2 * vote for weight, vote in votes[:5])


def duplicate(a, b):
    if abs(a["start"] - b["start"]) < 0.005 and abs(a["end"] - b["end"]) < 0.005:
        return True
    if a["feedback"] < 0 or b["feedback"] < 0:
        return False
    if a["category"] != b["category"] and {a["category"], b["category"]} & {"专业见解", "手动高光"}:
        return False
    return overlap(a, b) > 0.63


def discover(lines, groups, feedback=(), source=""):
    for item in groups:
        item.setdefault("category", "个人观点" if "个人观点" in item["reason"] else "讨论观点")
    candidates = find_highlights(lines) + groups
    local = [f for f in feedback if f["source"] == source]
    examples = [(features(f["quote"]), f["vote"]) for f in feedback if f["quote"] and f["source"] != source]
    for record in local:
        if not record.get("manual"):
            continue
        rows = [r for r in lines if r["start"] < record["end"] and r["end"] > record["start"]]
        if rows:
            item = candidate(rows, "手动高光", record["title"], "你在时间线上补标的片段。")
            item.update(start=record["start"], end=record["end"], shortParts=None, parts=None)
            candidates.append(item)
    if any(vote > 0 for _, vote in examples):
        for i, row in enumerate(lines):
            context = nearby(lines, i, 13)
            text = "".join(r["text"] for r in context)
            if len(text) >= 8 and preference(text, examples) >= 0.32 and not any(overlap(c, dict(start=row["start"], end=context[-1]["end"])) > 0.55 for c in candidates):
                candidates.append(candidate(context, "相似高光", row["text"].strip("。，, ")[:28], "与之前标为值得剪的原话相似，请核对语境。"))
    priority = {"观点交锋": 6, "调侃争议": 5, "价格反差": 5, "讨论观点": 4, "个人观点": 4, "专业见解": 3, "主播反应": 2}
    for c in candidates:
        exact = next((f for f in local if abs(f["start"]-c["start"]) < 0.005 and abs(f["end"]-c["end"]) < 0.005), None)
        vote = exact["vote"] if exact else 0
        c["feedback"] = vote
        if vote == 1 and exact.get("title"):
            c["editedTitle"] = exact["title"]
        # Learn from the actual cut, not an unrelated digression inside the event.
        cuts = c.get("shortParts") or []
        evidence = "".join(r["text"] for r in c["captions"] if any(
            part["start"] <= r["start"] < part["end"] for part in cuts))
        score = preference(evidence or c["quote"], examples)
        c["rank"] = priority.get(c["category"], 1) + 20 * vote + int(bool(PRICE.search(c["quote"]))) + 6 * max(-1, min(1, score))
    result = []
    for item in sorted(candidates, key=lambda c: -c["rank"]):
        if any(duplicate(c, item) for c in result):
            continue
        result.append(item)
    return result
