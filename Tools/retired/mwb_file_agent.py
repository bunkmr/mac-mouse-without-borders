#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
MWB 跨屏文件传输 —— Windows 侧接收端 (自建通道)

不依赖 MWB 官方协议，走一条我们自己的 TCP 通道，与已跑通的键鼠控制并行工作。
Mac 侧把文件推过来，本脚本接收后落盘到指定目录（默认 桌面\\MWB-Received），
并可选地把文件路径写入 Windows 剪贴板，这样在资源管理器里直接 Ctrl+V 就能粘贴。

用法:
    python mwb_file_agent.py                        # 默认 0.0.0.0:15110, 保存到桌面
    python mwb_file_agent.py --port 15110 --dir D:\\Inbox --key 'sX6+rG6?kP6,bM5-'
    python mwb_file_agent.py --no-clipboard         # 接收后不写剪贴板

依赖: 仅标准库。剪贴板写入走 PowerShell(Set-Clipboard)，无需 pywin32。
防火墙: 首次运行若弹出「是否允许访问网络」，请允许「专用网络」。
        或者手动放行: netsh advfirewall firewall add rule name="MWB File Agent" dir=in action=allow protocol=TCP localport=15110
"""

import argparse
import hmac
import hashlib
import os
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

MAGIC = b"MWBXFER1"
CHUNK = 256 * 1024
STATUS_OK = 0


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(min(CHUNK, n - len(buf)))
        if not chunk:
            raise ConnectionError(f"对端断开 (已收 {len(buf)}/{n} 字节)")
        buf += chunk
    return bytes(buf)


def recv_into_file(sock: socket.socket, dest: Path, size: int) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    remaining = size
    with open(dest, "wb") as f:
        while remaining > 0:
            chunk = sock.recv(min(CHUNK, remaining))
            if not chunk:
                raise ConnectionError(f"文件传输中断，还差 {remaining} 字节")
            f.write(chunk)
            remaining -= len(chunk)


def unique_path(dest: Path) -> Path:
    """同名文件自动加序号，绝不覆盖已有文件。"""
    if not dest.exists():
        return dest
    stem, suffix, parent = dest.stem, dest.suffix, dest.parent
    for i in range(1, 10000):
        cand = parent / f"{stem} ({i}){suffix}"
        if not cand.exists():
            return cand
    return parent / f"{stem} ({int(time.time())}){suffix}"


def set_clipboard_files(paths):
    """把文件路径写入 Windows 剪贴板（CF_HDROP 语义，资源管理器可直接粘贴）。"""
    if not paths:
        return False
    try:
        ps = "Set-Clipboard -Path @(" + ",".join(f"'{p}'" for p in paths) + ")"
        r = subprocess.run(
            ["powershell", "-NoProfile", "-NonInteractive", "-Command", ps],
            capture_output=True, timeout=15,
        )
        return r.returncode == 0
    except Exception as e:
        print(f"  [警告] 写剪贴板失败: {e}")
        return False


def reveal_in_explorer(paths):
    if not paths:
        return
    try:
        subprocess.Popen(
            ["explorer", "/select,", str(paths[0])],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    except Exception:
        pass


def handle_client(conn: socket.socket, addr, base_dir: Path, key: str,
                  use_clipboard: bool, do_reveal: bool):
    peer = f"{addr[0]}:{addr[1]}"
    try:
        conn.settimeout(30)
        magic = recv_exact(conn, len(MAGIC))
        if magic != MAGIC:
            print(f"  [{peer}] 非法握手 {magic!r}，已断开")
            conn.close()
            return

        # 挑战-响应认证（未配 key 时发全零挑战，客户端同样回全零）
        if key:
            challenge = os.urandom(16)
        else:
            challenge = b"\x00" * 16
        conn.sendall(challenge)
        client_hmac = recv_exact(conn, 32)

        if key:
            expect = hmac.new(key.encode("utf-8"), challenge, hashlib.sha256).digest()
            if not hmac.compare_digest(client_hmac, expect):
                print(f"  [{peer}] 认证失败（密钥不匹配），已断开")
                conn.sendall(struct.pack("<B", 1))
                conn.close()
                return
        conn.sendall(struct.pack("<B", STATUS_OK))

        (count,) = struct.unpack("<I", recv_exact(conn, 4))
        print(f"  [{peer}] 开始接收 {count} 个文件…")

        saved_paths, saved = [], 0
        for i in range(count):
            (nlen,) = struct.unpack("<I", recv_exact(conn, 4))
            raw_name = recv_exact(conn, nlen).decode("utf-8", errors="replace")
            (size,) = struct.unpack("<Q", recv_exact(conn, 8))

            # 防目录穿越：只取文件名，丢弃任何路径成分
            safe = os.path.basename(raw_name.replace("\\", "/")) or f"unnamed_{i}"
            dest = unique_path(base_dir / safe)

            print(f"    → [{i+1}/{count}] {safe}  ({size/1024:.1f} KB)")
            recv_into_file(conn, dest, size)
            saved_paths.append(str(dest))
            saved += 1

        msg = f"已保存 {saved} 个文件到 {base_dir}".encode("utf-8")
        conn.sendall(struct.pack("<BI", STATUS_OK, saved)
                     + struct.pack("<I", len(msg)) + msg)

        print(f"  [{peer}] 完成：{saved} 个文件 → {base_dir}")
        if use_clipboard and saved_paths:
            if set_clipboard_files(saved_paths):
                print(f"  [{peer}] 文件路径已写入剪贴板（资源管理器 Ctrl+V 即可粘贴）")
        if do_reveal and saved_paths:
            reveal_in_explorer(saved_paths)

    except Exception as e:
        print(f"  [{peer}] 出错: {type(e).__name__}: {e}")
        try:
            m = str(e).encode("utf-8", errors="replace")[:512]
            conn.sendall(struct.pack("<BI", 2, 0) + struct.pack("<I", len(m)) + m)
        except Exception:
            pass
    finally:
        try:
            conn.close()
        except Exception:
            pass


def main():
    # 行缓冲：重定向到日志文件或管道时也能实时看到进度
    try:
        sys.stdout.reconfigure(line_buffering=True)
        sys.stderr.reconfigure(line_buffering=True)
    except Exception:
        pass

    ap = argparse.ArgumentParser(description="MWB 跨屏文件传输接收端 (Windows)")
    ap.add_argument("--host", default="0.0.0.0", help="监听地址，默认 0.0.0.0")
    ap.add_argument("--port", type=int, default=15110, help="监听端口，默认 15110")
    ap.add_argument("--dir", default=None,
                    help="保存目录，默认 桌面\\MWB-Received")
    ap.add_argument("--key", default=None,
                    help="配对码（可选）。设置后启用 HMAC-SHA256 挑战-响应认证")
    ap.add_argument("--no-clipboard", action="store_true", help="接收后不写入剪贴板")
    ap.add_argument("--reveal", action="store_true", help="接收后在资源管理器中高亮显示")
    args = ap.parse_args()

    if args.dir:
        base_dir = Path(args.dir)
    else:
        desktop = Path(os.path.expanduser("~")) / "Desktop"
        if not desktop.exists():
            desktop = Path(os.path.expanduser("~"))
        base_dir = desktop / "MWB-Received"
    base_dir.mkdir(parents=True, exist_ok=True)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.host, args.port))
    srv.listen(8)

    print("=" * 62)
    print("  MWB 跨屏文件传输 · 接收端已启动")
    print(f"  监听   : {args.host}:{args.port}")
    print(f"  保存至 : {base_dir}")
    print(f"  认证   : {'HMAC-SHA256 已启用' if args.key else '未启用(建议加 --key 配对码)'}")
    print(f"  剪贴板 : {'关闭' if args.no_clipboard else '接收后自动写入'}")
    print("=" * 62)
    print("  在 Mac 侧：Finder 里选中文件 Cmd+C，或拖文件到屏幕边缘")
    print("  Ctrl+C 退出\n")

    try:
        while True:
            conn, addr = srv.accept()
            handle_client(conn, addr, base_dir, args.key or "",
                          not args.no_clipboard, args.reveal)
    except KeyboardInterrupt:
        print("\n已停止。")
    finally:
        srv.close()


if __name__ == "__main__":
    main()
