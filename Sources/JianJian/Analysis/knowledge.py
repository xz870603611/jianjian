"""Local PC-edition terminology. Aliases are ASR errors, not game facts."""
import re
from difflib import SequenceMatcher

# Reference vocabulary: https://xyq.yzz.cn/special/tools/zbtj.html
# https://xyq.yzz.cn/pa/htmldata/25/5235/5251/2007_08/107116_1.shtml
# https://xyq.yzz.cn/focus/202602/1762013.shtml
# Streamer names and recognition variants come from local commentary.
TOPICS = {
    "装备特技": ("笑里藏刀", "晶清诀", "罗汉金钟", "放下屠刀", "破血狂攻", "破碎无双",
               "伯牙绝弦", "野兽之力", "水清诀", "玉清诀", "慈航普度", "四海升平", "妙法之护",
               "流云诀", "凝滞术", "光辉之甲", "破甲术", "弱点击破", "琴音三叠"),
    "装备特效": ("无级别", "愤怒腰带", "永不磨损", "简易", "神佑", "专用装备"),
    "装备属性": ("双蓝字", "魔敏双加", "双加", "熔炼", "白板", "初伤", "总伤", "灵饰", "锻数"),
    "宝石": ("月亮石", "光芒石", "红玛瑙", "舍利子", "黑宝石", "太阳石", "翡翠石"),
    "召唤兽及道具": ("召唤兽", "貔貅", "神兜兜", "神兽", "兽诀", "须弥真言", "善恶有报", "力劈华山"),
    "角色及门派": ("剑侠客", "大唐官府", "化生寺", "狮驼岭", "普陀山", "方寸山", "凌波城", "女儿村"),
    "服务器与玩法": ("畅玩服", "时间服", "武神坛", "藏宝阁", "服战", "打图", "镇服之宝"),
    "直播称呼": ("梦幻老王", "梦幻百晓生", "旭旭宝宝", "宝哥", "风少"),
}
ALIASES = {
    "无级别": ("乌级别", "无极别"), "畅玩服": ("唱玩服", "蹭门服", "唱门服"),
    "笑里藏刀": ("效礼藏刀", "效力藏刀", "效率藏刀", "笑里藏导", "校里藏刀", "笑里藏到"),
    "笑里藏刀头": ("效率藏导头",), "晶清诀": ("晶清决", "晶清绝", "精清诀", "晶清觉"),
    "罗汉金钟": ("罗汉金中", "罗汉金盅"), "破血狂攻": ("破血狂功", "破血狂公"),
    "放下屠刀": ("放下图刀",), "愤怒腰带": ("奋动腰带", "分路腰带", "愤路腰带"),
    "愤怒特技腰带": ("分路特技腰带", "愤路特技腰带"),
    "愤怒放下": ("笨鹿放下", "分度放下", "分头放下", "分路放下"),
    "双蓝字": ("双兰子", "双栏子", "双蓝子"), "魔敏双加": ("磨免双加", "磨免双家"),
    "无级别白板": ("无级别白版",), "妙法之护加无级别": ("妙法之护家无级别",),
    "镇服之宝": ("振服之宝", "政府之宝"), "神兜兜": ("神都都", "神兜都"),
    "梦幻老王": ("孟范老王", "孟化老王"), "旭旭宝宝": ("续续宝宝",),
    "梦幻百晓生": tuple(prefix + name for prefix in ("梦幻", "孟范", "孟化")
                     for name in ("白小生", "百小生", "白晓生", "百晓生") if prefix + name != "梦幻百晓生"),
}
GAME = re.compile(r"梦幻西游|梦幻老王|梦幻百晓生|[畅唱]玩服|[无乌]级别|神兜兜|武神坛|剑侠客|愤怒.{0,3}腰带|双蓝字|藏宝阁|[孟梦][范化幻]老王|[孟梦][范化幻][白百][小晓]生")
EQUIPMENT = re.compile(r"腰带|熔炼|装备|锻造|特技|头盔|鉴定|双加|衣服|宝石|属性|神装|神器|魔力|防御")
NUMBER = re.compile(r"\d+(?:\.\d+)?(?:万亿|万|亿|千|元|块|头牛|%|点|级|孔|锻|段)?")
RISK = re.compile(r"成交|估价|报价|能买|能卖|万块|点防御|点伤害|[锻段]的|属性|[A-Za-z]{3,}|\d+G")


def in_game(text):
    if "梦幻西游手游" in text or "梦幻西游网页版" in text:
        return False
    return bool(GAME.search(text) or (EQUIPMENT.search(text) and
                re.search(r"旭旭宝宝|梦幻|神兽|镇服之宝|特技腰带|无极别|笑里藏刀|晶清诀|罗汉金钟", text)))


def correct_terms(rows, source=""):
    if not rows:
        return
    texts = [row["text"] for row in rows]
    for i, row in enumerate(rows):
        if row.get("proofread"):
            continue
        local = "".join(texts[max(0, i-3):i+4])
        context = source + " " + local
        text = texts[i]
        if "愤怒破碎" in context and re.search(r"腰带|装备|出货|价格|價格", context):
            text = text.replace("奔動破碎", "愤怒破碎").replace("奔动破碎", "愤怒破碎")
        if in_game(context):
            if "伯牙绝弦" in source and re.search(r"伯雅决闲|伯牙决弦|伯牙绝闲", local):
                text = re.sub(r"伯雅决闲|伯牙决弦|伯牙绝闲", "伯牙绝弦", text)
                text = text.replace("一家伯牙绝弦", "加伯牙绝弦")
            if "双蓝字" in source:
                text = text.replace("逆天的双丸子", "逆天的双蓝字")
                if "简易" in source and "双丸子" in local:
                    text = text.replace("除了剪一", "出了简易")
            for term, variants in ALIASES.items():
                if term == "愤怒放下" and "腰带" not in context:
                    continue
                for variant in variants:
                    text = text.replace(variant, term)
            if "宾利" in source and re.search(r"路虎|老头乐", local):
                text = re.sub(r"(?<=一台)兵力|(?<=从)兵力(?=变成)", "宾利", text)
            if EQUIPMENT.search(context) or re.search(r"藏[刀导]头", local):
                text = re.sub(r"双家(?=不|的衣服|属性|装备)", "双加", text).replace("双加不带好", "双加不太好")
                text = re.sub(r"(?<=无级别)分路(?=的话|特技|腰带)", "愤怒", text)
                if re.search(r"宝石|头盔|藏[刀导]头|腰带|熔炼", local):
                    text = re.sub(r"(?<=\d)段(?=的|宝石|保持|[，。 ]|$)", "锻", text)
                    text = re.sub(r"([一二三四五六七八九十])段保持", r"\1锻宝石", text.replace("锻保持", "锻宝石"))
                    text = re.sub(r"(?<=\d)G(?=的话|用)", "级", text)
        for term, heard in (("貔貅", "皮修"), ("血赚", "血转"), ("神兜兜", "神兽兽")):
            if term in source:
                text = text.replace(heard, term)
        row["proofread"] = True
        if text != texts[i]:
            row.setdefault("original", texts[i])
            row["text"] = text


def references(text):
    if not in_game(text):
        return ""
    matches = []
    for category, terms in TOPICS.items():
        hits = [word for word in terms if word in text]
        if hits:
            matches.append(category + "：" + "、".join(hits))
    if "畅玩服" in text:
        matches.append("畅玩服与时间服规则可能不同，禁止跨服套用价格或纪录")
    if re.search(r"成交|估价|报价", text):
        matches.append("区分主播估价、挂牌价与实际成交，保留原单位")
    return "；".join(matches)


def clean(value):
    return re.sub(r"[\s，。！？、,.!?]", "", value)


def review_audio(rows, audio, offset, source, recognize):
    """Re-listen to risky spans. Keep alternate readings separate from the evidence."""
    correct_terms(rows, source)
    pending = []
    for i, row in enumerate(rows):
        uncertain = row.pop("uncertain", False)
        if uncertain or RISK.search(row["text"]) or "original" in row or NUMBER.search(row["text"]):
            priority = int(uncertain) + 3 * int(bool(RISK.search(row["text"]))) + 2 * int(bool(NUMBER.search(row["text"])))
            pending.append((priority, i))
    # Bound extra decoding on long recordings, prioritizing uncertain price statements.
    for _, i in sorted(pending, key=lambda pair: -pair[0])[:12]:
        row = rows[i]
        start = max(0, int((row["start"] - offset - 0.12) * 16000))
        end = int((row["end"] - offset + 0.12) * 16000)
        if end - start < 16000:
            continue
        local = "".join(r["text"] for r in rows[max(0, i-2):i+3])
        hints = references(local + " " + source).split("；")
        terms = [part.split("：")[1] for part in hints if "：" in part]
        prompt = "普通话逐字稿。" + "、".join(terms)[:90]
        alternate = recognize(audio[start:end], prompt).strip()
        if not alternate:
            row["review"] = "复听未识别清楚，请核对原声"
            continue
        if NUMBER.findall(alternate.replace("段", "锻")) != NUMBER.findall(row["text"].replace("段", "锻")):
            row["review"] = "数字待核对 · 复听 " + alternate
        elif SequenceMatcher(None, clean(row["text"]), clean(alternate)).ratio() < 0.85 or (
                re.findall(r"买|卖|不|没|涨|跌", alternate) != re.findall(r"买|卖|不|没|涨|跌", row["text"])):
            row["review"] = "复听 " + alternate
