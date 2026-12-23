#!/usr/bin/env python3
"""Read a Skydive diagnostic export offline. Never print arbitrary input values."""
import argparse
from collections import Counter, deque
import json
import math
from pathlib import Path
import re

REASONS = {
    "paused": "会话暂停、前后台不一致或当前页面不允许控制",
    "oldView": "指令早于最近可操作画面，或仍在等待上次操作",
    "inputUnavailable": "输入或画面就绪条件不满足",
    "frameTimeout": "画面等待超时或画面不可用",
    "noVisibleChange": "操作后未观察到明显变化",
    "contextChanged": "传递期间操作环境发生变化",
    "screenChanged": "屏幕状态已经变化",
    "safetyCheck": "正在进行安全检查",
    "invalidAction": "指令参数无法使用",
    "unsupported": "设备不支持该操作",
    "deliveryFailed": "设备输入传递异常",
}
CLICK_ISSUES = {
    "systemEdge": "进入屏幕上下边缘限制区",
    "unsupportedButton": "不支持的点击按键",
    "multipleClicks": "单条指令请求多次点击",
    "missingPosition": "缺少可用位置",
    "invalidPosition": "位置无效或越界",
    "modifiers": "附带了修饰键",
}
MARKS = {"点击没反应", "英文求助或反复等待", "听不到或说不了话", "连接中断", "其他异常"}


def read_rows(source, counts):
    with source.open("rb") as stream:
        for line in stream:
            if not line.lstrip().startswith(b"{"):
                continue
            try:
                row = json.loads(line)
                stamp = row["time"]
                metrics = row.get("metrics") or {}
                labels = row.get("labels") or []
                if not (type(stamp) in (int, float) and math.isfinite(stamp)
                        and re.fullmatch("[0-9a-fA-F]{8}", row["launch"])
                        and all(type(row[key]) is int and row[key] >= 0 for key in ("session", "seq"))
                        and all(isinstance(row[key], str) for key in ("area", "level", "event"))
                        and isinstance(labels, list) and all(isinstance(s, str) for s in labels)
                        and isinstance(metrics, dict) and all(type(n) is int for n in metrics.values())):
                    raise ValueError
            except (ValueError, KeyError, TypeError, OverflowError, RecursionError):
                counts["bad"] += 1
                continue
            yield row, metrics, labels


def analyze(path):
    count = Counter()
    failures = Counter()
    # The session counter and command counter reset. Always include the launch ID.
    taps = {}
    rejected = {}
    recent = deque(maxlen=12)
    last_mark = None
    for row, m, tags in read_rows(path, count):
        count["rows"] += 1
        count["lost"] += max(0, m.get("dropped", 0))
        event = row["event"]
        number = m.get("command", 0)
        key = (row["launch"], row["session"], number)
        if row["level"] == "标记":
            count["marks"] += 1
            last_mark = next((s for s in tags if s in MARKS), "其他异常")
        if event == "服务明确阻止操作":
            count["blocked"] += 1
        elif event == "重复指令，返回原回执，不再执行":
            count["duplicate"] += 1
        elif event == "提示到达":
            remote = m.get("server") == 1
            count["remote" if remote else "local"] += 1
            candidate = (m.get("latin") == 1 and m.get("chinese") == 0 and
                         (m.get("help") == 1 or m.get("waiting") == 1 or "help" in tags))
            if candidate:
                count["serverHelp" if remote else "localHelp"] += 1
                count["repeatHelp"] += m.get("repeated") == 1
        elif event == "选择朗读语言":
            count["english"] += "english" in tags
            count["unsupported"] += m.get("supported") == 0
            count["fallback"] += m.get("localeFallback") == 1
        elif event == "完整回复过长，改播简短提示":
            count["short"] += 1
        elif event == "音视频与控制采样":
            count["samples"] += 1
            count["mute"] += m.get("muted") == 1 and m.get("playing") == 0
            count["silence"] += m.get("signal") == 0 and m.get("muted") == 0
        elif event == "前台主线程调度延迟":
            count["lag"] += 1
        if number <= 0:
            continue
        if event == "收到待执行指令" and "click" in tags:
            taps[key] = set()
        if key not in taps:
            continue
        tap = taps[key]
        if event == "点击参数未通过本机检查":
            rejected[key] = next((CLICK_ISSUES[s] for s in tags if s in CLICK_ISSUES), "点击参数无效")
        elif event == "连续手势尚未结束，无法单击":
            rejected[key] = "连续手势未结束"
        elif event == "调用设备触控接口":
            tap.add("called")
        elif event == "设备触控接口已返回":
            tap.add("returned")
        elif event == "操作后画面确认通过":
            tap.add("screen")
        elif event == "回执已交给数据通道":
            tap.add("receipt")
        elif event in ("指令未完成", "指令处理任务被取消", "指令处理完成"):
            if event == "指令未完成":
                outcome = next((REASONS[s] for s in tags if s in REASONS), "其他异常")
                if "invalidAction" in tags:
                    outcome = rejected.get(key, outcome)
                elif "paused" in tags and m.get("permitted") == 0:
                    outcome = "Skydive 在前台时禁止普通点击"
                failures[outcome] += 1
            elif event == "指令处理任务被取消":
                outcome = "任务被取消"
            else:
                outcome = "画面确认通过" if "screen" in tap else "处理结束，缺少画面确认"
            tap.add("finished")
            # Output only locally defined vocabulary and validated numeric indices.
            recent.append(f"{key[0]} / 会话 {key[1]} / 点击 {number}  {outcome}")
    print(f"有效事件 {count['rows']} 条，无法解析 {count['bad']} 条，事件中报告丢弃 {count['lost']} 条")
    if not count["rows"]:
        return False
    if last_mark:
        print(f"问题标记 {count['marks']} 个，最后一次为“{last_mark}”")
    for stages in taps.values():
        count.update(stages)
    print(f"点击指令 {len(taps)} 次，调用接口 {count['called']} 次，接口返回 {count['returned']} 次，"
          f"画面确认通过 {count['screen']} 次，交出回执 {count['receipt']} 次")
    print(f"缺少结束记录 {len(taps) - count['finished']} 次。全部操作中明确阻止 {count['blocked']} 次，"
          f"复用回执 {count['duplicate']} 次")
    for reason, n in failures.most_common():
        print(f"  {reason} {n} 次")
    for item in recent:
        print("  " + item)
    print(f"进入显示处理的提示中，服务端 {count['remote']} 次，本地 {count['local']} 次")
    print(f"含拉丁字母且未见汉字的求助或等待提示，服务端 {count['serverHelp']} 次，"
          f"本地 {count['localHelp']} 次，其中疑似重复 {count['repeatHelp']} 次")
    print(f"选择英文朗读 {count['english']} 次，语言不受支持 {count['unsupported']} 次，"
          f"回退系统语言 {count['fallback']} 次，改播短提示 {count['short']} 次")
    print(f"音视频采样 {count['samples']} 次，未朗读时麦克风未发送 {count['mute']} 次，"
          f"发送时未检出声音 {count['silence']} 次，前台调度延迟 {count['lag']} 次")
    print("仅统计文件中可关联的事件。画面变化不能证明点中了目标，文字特征也不能确定语种。")
    return True


def main():
    parser = argparse.ArgumentParser(description="在本机分析 Skydive 诊断文件，不联网。")
    parser.add_argument("file", type=Path, help="从诊断日志页导出的 txt 文件")
    args = parser.parse_args()
    try:
        return 0 if analyze(args.file) else 1
    except OSError:
        print("无法读取诊断文件，请检查文件路径和权限。")
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
