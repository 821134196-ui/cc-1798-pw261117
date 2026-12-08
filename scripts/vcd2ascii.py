#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""vcd2ascii.py — 把 Icarus VCD 渲染成逐拍（每拍一行）的 ASCII 波形表。

第 N 行 = 第 N 拍期间总线上的值，在该拍中间的时钟下降沿采样：
寄存器输出（上一上升沿更新）与本拍内变化的激励都已是稳定值，
即“本拍末尾上升沿所看到、所作用的值”。事件列 evt 表示该拍末尾
上升沿发生的动作：

    P = 命令写入(cmd_valid & cmd_ready)   C = cancel 有效
    T = 引擎取走队首(take)                D = 队首被丢弃(drop)
    B = 数据拍握手(tx_valid & tx_ready)   L = 末拍握手(B 且 tx_last)
    S = 背压保持(tx_valid & ~tx_ready)

注意：iverilog 会把跨作用域互联的同一信号用同一个 VCD 标识符转储
（如 tb 的 cmd_valid 与 dut 的 cmd_valid_i），本脚本按标识符合并别名。

用法：
    python3 -I scripts/vcd2ascii.py build/tb_tx_engine.vcd \
        --signals clk rst_n cmd_valid cmd_ready cancel tx_valid tx_ready tx_data tx_last \
        [--start N] [--end M] [--clk clk] [--edge fall|rise]
"""
import argparse
import sys


def parse_vcd(path):
    """返回 (widths, names, changes)。
    widths: id -> 位宽; names: id -> [全名, ...](别名); changes: [(time, [(id, bits)])]。"""
    widths = {}
    names = {}
    changes = []
    scope = []
    cur_time = 0
    cur_changes = None
    in_header = True
    with open(path, "r") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            if in_header:
                if line.startswith("$scope"):
                    scope.append(line.split()[2])
                elif line.startswith("$upscope"):
                    scope.pop()
                elif line.startswith("$var"):
                    parts = line.split()
                    # $var <type> <width> <id> <name> $end
                    width = int(parts[2])
                    ident = parts[3]
                    full = ".".join(scope + [parts[4]])
                    widths[ident] = width
                    names.setdefault(ident, []).append(full)
                elif line.startswith("$enddefinitions"):
                    in_header = False
                continue
            if line.startswith("#"):
                if cur_changes is not None:
                    changes.append((cur_time, cur_changes))
                cur_time = int(line[1:])
                cur_changes = []
            elif line.startswith("$"):
                continue  # $dumpvars/$end 等
            elif line[0] in "01xXzZ":
                cur_changes.append((line[1:], line[0].lower()))
            elif line[0] in "bB":
                bits, ident = line[1:].split()
                cur_changes.append((ident, bits.lower()))
    if cur_changes is not None:
        changes.append((cur_time, cur_changes))
    return widths, names, changes


def find_id(names, want):
    """按全名或后缀 .name 精确匹配；同一标识符的多个别名不视为歧义。"""
    hits = set()
    for ident, aliases in names.items():
        for full in aliases:
            if full == want or full.endswith("." + want):
                hits.add(ident)
                break
    if len(hits) == 1:
        return hits.pop()
    if not hits:
        return None
    sys.exit("error: signal %r is ambiguous: %s" %
             (want, [n for i in hits for n in names[i]]))


def sample_cycles(widths, changes, clk_id, edge):
    """在每个 clk 指定边沿（应用完该时刻全部变化后）采样一次全部信号。"""
    state = {i: "x" * w for i, w in widths.items()}
    rows = []
    clk_prev = "1" if edge == "fall" else "0"
    want_prev, want_now = ("1", "0") if edge == "fall" else ("0", "1")
    for _t, chs in changes:
        for ident, val in chs:
            state[ident] = val
        clk_now = state[clk_id]
        if clk_prev == want_prev and clk_now == want_now:
            rows.append(dict(state))
        clk_prev = clk_now
    return rows


def fmt(bits, width):
    if width == 1:
        return bits
    if "x" in bits or "z" in bits:
        return "X" * ((width + 3) // 4)
    return ("%0*x" % ((width + 3) // 4, int(bits, 2))).upper()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("vcd")
    ap.add_argument("--signals", nargs="+", required=True)
    ap.add_argument("--clk", default="clk")
    ap.add_argument("--start", type=int, default=1, help="起始拍（含，从 1 计）")
    ap.add_argument("--end", type=int, default=1 << 30, help="结束拍（含）")
    ap.add_argument("--edge", choices=["fall", "rise"], default="fall",
                    help="采样边沿，默认下降沿（测试台在下降沿驱动激励）")
    args = ap.parse_args()

    widths, names, changes = parse_vcd(args.vcd)
    clk_id = find_id(names, args.clk)
    if clk_id is None:
        sys.exit("error: clock %r not found" % args.clk)
    rows = sample_cycles(widths, changes, clk_id, args.edge)

    sig_ids = []
    for s in args.signals:
        ident = find_id(names, s)
        if ident is None:
            sys.exit("error: signal %r not found in VCD" % s)
        sig_ids.append((s, ident))

    # 事件列需要的信号（找不到则跳过）
    ev = {}
    for key in ("cmd_valid", "cmd_ready", "cancel", "take", "drop",
                "tx_valid", "tx_ready", "tx_last"):
        ev[key] = find_id(names, key)

    def bit(row, key):
        i = ev.get(key)
        return i is not None and row.get(i, "0") == "1"

    # 列宽
    col_w = []
    for name, ident in sig_ids:
        w = widths[ident]
        vw = 1 if w == 1 else (w + 3) // 4
        col_w.append(max(len(name), vw))

    sel = [r for n, r in enumerate(rows, start=1) if args.start <= n <= args.end]

    header = "cyc | " + " | ".join(n.rjust(w) for (n, _), w in zip(sig_ids, col_w)) + " | evt"
    print(header)
    print("-" * len(header))
    for n, row in enumerate(rows, start=1):
        if not (args.start <= n <= args.end):
            continue
        cols = []
        for (name, ident), w in zip(sig_ids, col_w):
            width = widths[ident]
            cols.append(fmt(row.get(ident, "x" * width), width).rjust(w))
        evt = ""
        if bit(row, "cmd_valid") and bit(row, "cmd_ready"):
            evt += "P"
        if bit(row, "cancel"):
            evt += "C"
        if bit(row, "take"):
            evt += "T"
        if bit(row, "drop"):
            evt += "D"
        if bit(row, "tx_valid") and bit(row, "tx_ready"):
            evt += "L" if bit(row, "tx_last") else "B"
        elif bit(row, "tx_valid"):
            evt += "S"
        print("%3d | %s | %s" % (n, " | ".join(cols), evt))
    print("(%d cycles total, showing %d)" % (len(rows), len(sel)))


if __name__ == "__main__":
    main()
