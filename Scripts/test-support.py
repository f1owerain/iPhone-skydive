#!/usr/bin/env python3
"""Offline checks on synthetic diagnostic files and the local logging boundary."""
import json
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "Examples/CellUseDemo"
SECRET = "SENSITIVE_EXAMPLE_DO_NOT_ECHO"


def row(event, serial=1, command=1, session=1, labels=None, **fields):
    return json.dumps(dict(time=1_800_000_000_000, launch="1200ABCD", session=session,
                           seq=serial, level="记录", area="指令", event=event, labels=labels,
                           metrics={"command": command, **fields}), ensure_ascii=False)


def invoke(lines, expected=0):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "诊断 文件.txt"
        path.write_text("\n".join(lines), encoding="utf-8")
        cmd = [sys.executable, "-I", "-B", "-X", "utf8", str(ROOT / "Scripts/analyze-support.py"), str(path)]
        result = subprocess.run(cmd, encoding="utf-8", capture_output=True)
        if result.returncode != expected or result.stderr:
            raise AssertionError("unexpected analyzer exit or stderr")
        if SECRET in result.stdout:
            raise AssertionError("analyzer echoed arbitrary input")
        return result.stdout


class Tests(unittest.TestCase):
    def test_clicks(self):
        lines = ["Skydive 本地诊断 v1 · 最近 30 分钟"]
        for i, event in enumerate(["收到待执行指令", "调用设备触控接口", "设备触控接口已返回",
                                   "操作后画面确认通过", "指令处理完成", "回执已交给数据通道"]):
            lines.append(row(event, i+1, labels=["click"]))
        lines += [row("收到待执行指令", 7, session=2, labels=["click"]),
                  row("点击参数未通过本机检查", 8, session=2, labels=["systemEdge"]),
                  row("指令未完成", 9, session=2, labels=["click", "invalidAction"]),
                  row("收到待执行指令", 10, command=2, labels=["click"]),
                  row("指令未完成", 11, command=2, labels=["click", "noVisibleChange"]),
                  row("收到待执行指令", 12, command=3, labels=["scroll"]),
                  row("服务明确阻止操作", 13), row("重复指令，返回原回执，不再执行", 14),
                  row("收到待执行指令", 15, command=4, labels=["click"])]
        out = invoke(lines)
        for expected in ["点击指令 4 次", "调用接口 1 次", "画面确认通过 1 次", "交出回执 1 次",
                         "进入屏幕上下边缘限制区 1 次", "操作后未观察到明显变化 1 次",
                         "明确阻止 1 次", "复用回执 1 次", "缺少结束记录 1 次"]:
            self.assertIn(expected, out)

    def test_language_and_sound(self):
        out = invoke([row("提示到达", 1, server=1, latin=1, chinese=0, waiting=1, repeated=0),
                      row("提示到达", 2, server=1, latin=1, chinese=0, help=1, repeated=1),
                      row("提示到达", 3, server=0, latin=1, chinese=1, help=1),
                      row("选择朗读语言", 4, labels=["english"], supported=1, localeFallback=1),
                      row("选择朗读语言", 5, labels=["chinese"], supported=0),
                      row("音视频与控制采样", 6, muted=1, playing=0),
                      row("音视频与控制采样", 7, muted=1, playing=1)])
        self.assertIn("服务端 2 次，本地 0 次，其中疑似重复 1 次", out)
        self.assertIn("选择英文朗读 1 次，语言不受支持 1 次，回退系统语言 1 次", out)
        self.assertIn("未朗读时麦克风未发送 1 次", out)

    def test_marker_and_incomplete_input(self):
        mark = json.loads(row("用户标记", labels=["点击没反应", SECRET]))
        mark["level"] = "标记"
        bad = dict(mark, launch=SECRET)
        out = invoke([json.dumps(mark), json.dumps(bad), row(SECRET, labels=[SECRET]), '{"time":', "{}"])
        self.assertIn("最后一次为“点击没反应”", out)
        self.assertIn("无法解析 3 条", out)
        invoke(["{}", SECRET], expected=1)

    def test_local_storage_contract(self):
        core = (APP / "SupportTrace.swift").read_text(encoding="utf-8")
        self.assertIn("static let maxBytes = 100_000_000", core)
        self.assertIn("static let retention: TimeInterval = 7 * 86_400", core)
        self.assertIn("as? Bool ?? true", core)
        self.assertIn("isExcludedFromBackup = true", core)
        self.assertIn("_ event: StaticString", core)
        for file in ["SupportTrace", "SupportContext", "SupportLogView", "ReplyTrace"]:
            src = (APP / (file + ".swift")).read_text(encoding="utf-8")
            for forbidden in ["URLSession", "http://", "https://", "UIPasteboard", "Data(contentsOf:URL(",
                              "error.localizedDescription", "error.userInfo", "FileManager.default.ubiquity"]:
                self.assertNotIn(forbidden, src)
        self.assertNotIn("extension String: TraceLabel", core)
        self.assertNotRegex(core, r"\b(let|var)\s+(text|content|url|token|key|payload|address):\s*String\b")

    def test_analysis_matches_swift(self):
        cli = (ROOT / "Scripts/analyze-support.py").read_text(encoding="utf-8")
        swift = "\n".join(p.read_text(encoding="utf-8") for p in APP.glob("*.swift"))
        for title in re.findall(r'event == "([^"]+)"', cli):
            self.assertIn('"' + title + '"', swift)
        for issue in re.findall(r'blockSelfTap\("(\w+)"', (APP / "ProbeModel.swift").read_text(encoding="utf-8")):
            self.assertRegex((APP / "SupportContext.swift").read_text(encoding="utf-8"), r"\b" + issue + r"\b")


if __name__ == "__main__":
    unittest.main()
