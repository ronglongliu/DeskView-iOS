#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
DeskView server v2.2 —— Windows 桌面 H.264 / HEVC 低延迟推流（单文件，零第三方依赖）

新增：运行时编码切换（App 点“编码格式”会调 /switch，服务端热切换编码器，
      客户端自动重连并在响应头拿到新 codec）

接口：
    GET /stream                 裸 H.264 / HEVC Annex-B（响应头 X-DeskView-Codec）
    GET /info                   状态（codec / fps / bitrate / 统计）
    GET /switch?encoder=h264    运行时切换编码器（hevc / h264）
    GET /health                 健康检查

用法：
    python deskserver2.py --port 8088 --fps 30 --bitrate 8M --encoder hevc
"""
import argparse
import json
import os
import shutil
import socket
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "2.3"

# 名称 -> (ffmpeg 参数, codec, 中文说明)
ENCODERS = {
    "hevc":       (["-c:v", "hevc_amf", "-usage", "ultralowlatency", "-rc", "cbr"],
                   "hevc", "AMD VCE HEVC (H.265) 硬件编码"),
    "h264":       (["-c:v", "h264_amf", "-quality", "speed", "-rc", "cbr"],
                   "h264", "AMD VCE H.264 硬件编码"),
    "hevc_nvenc": (["-c:v", "hevc_nvenc", "-preset", "p4", "-tune", "ll", "-rc", "cbr"],
                   "hevc", "NVIDIA NVENC HEVC 硬件编码"),
    "h264_nvenc": (["-c:v", "h264_nvenc", "-preset", "p4", "-tune", "ll", "-rc", "cbr"],
                   "h264", "NVIDIA NVENC H.264 硬件编码"),
    "mf":         (["-c:v", "h264_mf"], "h264", "Windows Media Foundation H.264"),
    "qsv":        (["-c:v", "h264_qsv", "-preset", "veryfast"], "h264", "Intel QuickSync H.264"),
    "x264":       (["-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency"],
                   "h264", "x264 软件编码（兜底）"),
}

ARGS = None
SRC = None


def find_ffmpeg():
    exe = shutil.which("ffmpeg")
    if exe:
        return exe
    local_appdata = os.environ.get("LOCALAPPDATA", "")
    candidates = []
    if local_appdata:
        candidates.append(os.path.join(local_appdata, "Microsoft", "WinGet", "Links", "ffmpeg.exe"))
    candidates.extend([r"C:\ffmpeg\bin\ffmpeg.exe",
                       r"C:\Program Files\ffmpeg\bin\ffmpeg.exe"])
    for c in candidates:
        if os.path.isfile(c):
            return c
    return "ffmpeg"


def parse_bitrate(v):
    """'8M' -> 8388608, '4000k' -> 4096000, 8000000 -> 8000000"""
    if isinstance(v, (int, float)):
        return int(v)
    t = str(v).strip().lower()
    try:
        if t.endswith("m"):
            return int(float(t[:-1]) * 1024 * 1024)
        if t.endswith("k"):
            return int(float(t[:-1]) * 1024)
        return int(float(t))
    except Exception:
        return 8 * 1024 * 1024


def fmt_bitrate(bits):
    if bits >= 1024 * 1024:
        return "%dM" % max(1, round(bits / 1024.0 / 1024.0))
    return "%dk" % max(1, round(bits / 1024.0))


def find_idr(ring, codec, end=None):
    """从 ring 里找最后一个「参数集 + 关键帧」的起始偏移。"""
    if end is None:
        end = len(ring)
    if codec == "hevc":
        pats = (b"\x00\x00\x00\x01\x40", b"\x00\x00\x01\x40",
                b"\x00\x00\x00\x01\x42", b"\x00\x00\x00\x01\x44",
                b"\x00\x00\x00\x01\x26", b"\x00\x00\x00\x01\x28",
                b"\x00\x00\x01\x26", b"\x00\x00\x01\x28")
    else:
        pats = (b"\x00\x00\x00\x01\x67", b"\x00\x00\x01\x67",
                b"\x00\x00\x00\x01\x65", b"\x00\x00\x01\x65")
    for p in pats:
        idx = ring.rfind(p, 0, end)
        if idx >= 0:
            return idx
    return -1


class VideoSource(object):
    RING = 12 * 1024 * 1024

    def __init__(self, ffmpeg, width, fps, bitrate, encoder):
        self.ffmpeg = ffmpeg
        self.width = width
        self.fps = fps
        self.bitrate = bitrate
        self.encoder = encoder
        self.reload_encoder(encoder)

        self.cv = threading.Condition()
        self.ring = bytearray()
        self.total = 0
        self.started = time.time()
        self.last_data_time = 0.0
        self.keyframes = 0
        self.proc = None
        self.err = ""
        self.running = True
        self.restarts = 0

    def reload_encoder(self, name):
        if name not in ENCODERS:
            return False
        args, codec, desc = ENCODERS[name]
        self.encoder = name
        self.enc_args = list(args)
        self.codec = codec
        self.enc_desc = desc
        return True

    def switch_encoder(self, name):
        """运行时热切换编码器：停掉 ffmpeg，重置缓冲，用新编码器重启。"""
        if name not in ENCODERS:
            return False
        old = self.encoder
        self.reload_encoder(name)
        self.restart_now = True
        # 杀掉当前 ffmpeg，supervise 循环会自动用新参数拉起
        if self.proc and self.proc.poll() is None:
            try:
                self.proc.kill()
            except Exception:
                pass
        with self.cv:
            self.ring = bytearray()
            self.total = 0
            self.cv.notify_all()
        self.err = ""
        return old != name

    def restart_stream(self):
        """参数（码率/帧率）变了，重启 ffmpeg 输出。"""
        if self.proc and self.proc.poll() is None:
            try:
                self.proc.kill()
            except Exception:
                pass
        with self.cv:
            self.ring = bytearray()
            self.total = 0
            self.cv.notify_all()
        self.err = ""
        return True

    def build_cmd(self):
        vf = "ddagrab=0:framerate=%d,hwdownload,format=bgra" % self.fps
        if self.width:
            vf += ",scale=%d:-2:flags=fast_bilinear" % self.width
        vf += ",fps=fps=%d,format=nv12" % self.fps

        gop = max(1, int(self.fps))
        bits = parse_bitrate(self.bitrate)
        # 低延迟关键：buflen 只保留 250ms，避免编码器攒满 1 秒才出帧
        bufsize = fmt_bitrate(max(256 * 1024, bits // 4))
        cmd = [self.ffmpeg, "-hide_banner", "-loglevel", "warning", "-nostdin",
               "-filter_complex", vf] + self.enc_args + [
            "-b:v", self.bitrate,
            "-maxrate", self.bitrate,
            "-bufsize", bufsize,
            "-g", str(gop),
            "-pix_fmt", "nv12",
        ]
        if self.codec == "h264":
            cmd += ["-bf", "0", "-bsf:v", "dump_extra=freq=keyframe"]
        cmd += ["-flush_packets", "1", "-f", self.codec, "-"]
        return cmd

    def start(self):
        threading.Thread(target=self._supervise, daemon=True).start()

    def _supervise(self):
        while self.running:
            try:
                self.proc = subprocess.Popen(
                    self.build_cmd(), stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE, bufsize=0)
                threading.Thread(target=self._read_err, args=(self.proc,),
                                 daemon=True).start()
                self._pump(self.proc)
            except Exception as e:
                self.err = "%s: %s" % (type(e).__name__, e)
            finally:
                p, self.proc = self.proc, None
                if p and p.poll() is None:
                    try:
                        p.kill()
                    except Exception:
                        pass
            if self.running:
                self.restarts += 1
                time.sleep(1.0)

    def _read_err(self, proc):
        try:
            for line in iter(proc.stderr.readline, b""):
                t = line.decode("utf-8", "ignore").strip()
                if t and "B-frame" not in t and "duplicated" not in t:
                    self.err = t[-300:]
        except Exception:
            pass

    def _pump(self, proc):
        out = proc.stdout
        if self.codec == "hevc":
            kf = (b"\x00\x00\x00\x01\x26", b"\x00\x00\x00\x01\x28", b"\x00\x00\x01\x26")
        else:
            kf = (b"\x00\x00\x00\x01\x65", b"\x00\x00\x01\x65")
        while self.running:
            chunk = out.read(32768)
            if not chunk:
                break
            with self.cv:
                self.ring += chunk
                self.total += len(chunk)
                if len(self.ring) > self.RING:
                    del self.ring[:len(self.ring) - self.RING]
                self.last_data_time = time.time()
                if any(p in chunk for p in kf):
                    self.keyframes += 1
                self.cv.notify_all()

    def snapshot(self, cursor):
        with self.cv:
            head = self.total - len(self.ring)
            if cursor is None or cursor < head:
                idx = find_idr(self.ring, self.codec)
                cursor = head + idx if idx >= 0 else (self.total if cursor is None else head)
            elif cursor > self.total:
                cursor = self.total
            return bytes(self.ring[cursor - head:]), self.total

    def stop(self):
        self.running = False
        if self.proc:
            try:
                self.proc.kill()
            except Exception:
                pass


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "DeskView/" + VERSION

    def setup(self):
        BaseHTTPRequestHandler.setup(self)
        # 关键：关闭 Nagle，否则小包会被延迟最多 40ms 再发，直接影响"实时"手感
        try:
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except Exception:
            pass

    def log_message(self, fmt, *a):
        pass

    def _ok(self):
        if not ARGS.token:
            return True
        return ("token=" + ARGS.token) in self.path.split("?", 1)[-1]

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path, _, qs = self.path.partition("?")
        if not self._ok():
            self._json({"error": "unauthorized"}, 401)
            return
        try:
            if path == "/stream":
                self.stream_video()
            elif path == "/switch":
                params = {}
                for kv in qs.split("&"):
                    if "=" in kv:
                        k, _, v = kv.partition("=")
                        params[k.lower()] = v
                enc = params.get("encoder", "").lower()
                if enc and enc not in ENCODERS:
                    self._json({"error": "unknown encoder", "choices": list(ENCODERS)}, 400)
                    return
                if params.get("bitrate"):
                    SRC.bitrate = params["bitrate"]
                if params.get("fps"):
                    try:
                        SRC.fps = max(1, min(120, int(params["fps"])))
                    except Exception:
                        pass
                changed = SRC.switch_encoder(enc) if enc else SRC.restart_stream()
                self._json({"ok": True, "encoder": SRC.encoder, "codec": SRC.codec,
                            "bitrate": SRC.bitrate, "fps": SRC.fps,
                            "changed": bool(changed)})
            elif path == "/info":
                self._json(self.info())
            elif path == "/health":
                self._json({"ok": True, "codec": SRC.codec, "encoder": SRC.encoder})
            else:
                self.index()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            self.close_connection = True

    def info(self):
        s = SRC
        return {
            "app": "DeskView", "version": VERSION,
            "host": socket.gethostname(),
            "encoder": s.encoder, "codec": s.codec, "encoder_desc": s.enc_desc,
            "width": s.width, "fps": s.fps, "bitrate": s.bitrate,
            "bytes": s.total, "keyframes": s.keyframes,
            "age": round(time.time() - s.last_data_time, 2) if s.last_data_time else None,
            "uptime": int(time.time() - s.started),
            "restarts": s.restarts,
            "error": s.err or None,
        }

    def index(self):
        i = self.info()
        live = i["age"] is not None and i["age"] < 3
        html = """<!doctype html><meta charset=utf-8><title>DeskView</title>
<body style="background:#0b1020;color:#dfe6ff;font:15px -apple-system,system-ui;padding:24px">
<h2>DeskView %s</h2>
<p>状态 <b style="color:%s">%s</b> · <b>%s</b> · %sfps · %s</p>
<p><a style="color:#7cc4ff" href="/switch?encoder=h264">切到 H.264</a> ·
   <a style="color:#7cc4ff" href="/switch?encoder=hevc">切到 HEVC</a></p>
<p style="color:#8899bb">%s</p></body>""" % (
            VERSION, "#6ee7a8" if live else "#ff8080",
            "运行中" if live else "无画面",
            i["encoder_desc"], i["fps"], i["bitrate"], i["error"] or "无错误")
        body = html.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def stream_video(self):
        self.send_response(200)
        self.send_header("Content-Type", "video/" + SRC.codec)
        self.send_header("X-DeskView-Codec", SRC.codec)
        self.send_header("X-DeskView-FPS", str(SRC.fps))
        self.send_header("Cache-Control", "no-store, no-cache")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()

        codec_at_start = SRC.codec
        cursor = None
        idle = 0.0
        while True:
            # 编码切换后主动断开，客户端会重连并拿到新 codec
            if SRC.codec != codec_at_start:
                break
            data, cursor = SRC.snapshot(cursor)
            if data:
                idle = 0.0
                self.wfile.write(b"%X\r\n" % len(data))
                self.wfile.write(data)
                self.wfile.write(b"\r\n")
                self.wfile.flush()
            else:
                idle += 0.015
                if idle > 5.0:
                    break
                time.sleep(0.015)


def main():
    global ARGS, SRC
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8088)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--fps", type=int, default=30)
    ap.add_argument("--bitrate", default="8M")
    ap.add_argument("--encoder", default="hevc", choices=list(ENCODERS))
    ap.add_argument("--ffmpeg", default="")
    ap.add_argument("--token", default="")
    ap.add_argument("--list-encoders", action="store_true")
    ARGS = ap.parse_args()

    if ARGS.list_encoders:
        for k, v in ENCODERS.items():
            print("%-11s [%s] %s" % (k, v[1], v[2]))
        return

    ff = ARGS.ffmpeg or find_ffmpeg()
    SRC = VideoSource(ff, ARGS.width, ARGS.fps, ARGS.bitrate, ARGS.encoder)
    SRC.start()

    print("[DeskView %s] ffmpeg  = %s" % (VERSION, ff))
    print("[DeskView %s] encoder = %s (%s)" % (VERSION, ARGS.encoder, SRC.enc_desc))
    print("[DeskView %s] stream  = http://%s:%d/stream (%dfps %s)" % (
        VERSION, ARGS.bind, ARGS.port, ARGS.fps, ARGS.bitrate))
    print("[DeskView %s] switch  = http://%s:%d/switch?encoder=h264|hevc" % (
        VERSION, ARGS.bind, ARGS.port))

    srv = ThreadingHTTPServer((ARGS.bind, ARGS.port), Handler)
    srv.daemon_threads = True
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        SRC.stop()


if __name__ == "__main__":
    main()
