#!/bin/bash
# 拖入视频（mp4/mkv/mov...）或已有 .srt → 输出同名 .zh.srt
# 翻译后端：TRANSLATE_BACKEND=ollama（默认）|openai|apple
#   ollama: OLLAMA_HOST、OLLAMA_MODEL
#   openai: LLM_BASE_URL、LLM_API_KEY、LLM_MODEL（OpenAI 兼容 /chat/completions）
#   apple:  Apple 系统端侧 Translation 框架（macOS 26+，完全离线）
# 其他：SUB_LANG=ja|ko|auto（默认 auto），SUB_BATCH=30
#   MUX_VIDEO=1（默认）|0：翻译完成后把中文字幕封装进视频（软字幕，默认显示，播放器可隐藏）
#     MP4/MOV → 原名_带字幕.mp4（mov_text，仅音频非 AAC 时转码）；其他 → 原名_带字幕.mkv（SRT，视频 copy）
# 合并模式：--merge <视频> <字幕.srt> 可重复；直接封装软字幕，不识别不翻译（供 GUI 拖拽视频+SRT）
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export PYTHONUNBUFFERED=1

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODEL_PATH="${SUB_MODEL:-$HOME/.cache/whisper/ggml-large-v3.bin}"
MODEL_URL="${SUB_MODEL_URL:-https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin}"
MODEL_URL_FALLBACK="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin"
VAD_MODEL_PATH="${SUB_VAD_MODEL:-$HOME/.cache/whisper/ggml-silero-v5.1.2.bin}"
VAD_MODEL_URL="${SUB_VAD_MODEL_URL:-https://hf-mirror.com/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin}"
VAD_MODEL_URL_FALLBACK="https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin"
# 语音识别后端：auto（默认，有 Qwen3-ASR 时优先用）| qwen | whisper | cloud | apple
#   cloud: 云端 qwen-audio-3.0-asr-flash，复用 LLM_BASE_URL / LLM_API_KEY，音频会上传
#   apple: Apple 系统端侧 SpeechAnalyzer/SpeechTranscriber（macOS 26+，完全离线）
ASR_BACKEND="${ASR_BACKEND:-auto}"
QWEN_ASR_MODEL="${QWEN_ASR_MODEL:-$HOME/.cache/qwen3-asr/Qwen3-ASR-1.7B-8bit}"
QWEN_ASR_ALIGNER="${QWEN_ASR_ALIGNER:-$HOME/.cache/qwen3-asr/Qwen3-ForcedAligner-0.6B}"
QWEN_ASR_PY="${QWEN_ASR_PY:-}"
LANG_MODE="${SUB_LANG:-auto}"
MUX_VIDEO="${MUX_VIDEO:-1}"
MIN_MODEL_SIZE="${SUB_MIN_MODEL_SIZE:-100000000}"
VAD_MIN_SIZE="${SUB_VAD_MIN_SIZE:-500000}"
TRANSLATE_BACKEND="${TRANSLATE_BACKEND:-ollama}"
OLLAMA_HOST="${OLLAMA_HOST:-http://127.0.0.1:11434}"
OLLAMA_MODEL="${OLLAMA_MODEL:-qwen3:14b}"
export TRANSLATE_BACKEND OLLAMA_HOST OLLAMA_MODEL
export LLM_BASE_URL LLM_API_KEY LLM_MODEL LLM_TIMEOUT

if [ "$#" -eq 0 ]; then
  echo "把视频文件或 .srt 字幕文件拖到本图标上即可；也可 --merge 视频 字幕.srt 直接合并。"
  exit 1
fi

# 参数解析：--merge <视频> <字幕.srt> 为直接合并对，其余为常规生成输入
inputs=()
merges=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --merge)
      if [ "$#" -lt 3 ]; then
        echo "--merge 需要视频和字幕两个参数"
        exit 1
      fi
      merges+=("$2" "$3")
      shift 3 ;;
    *) inputs+=("$1"); shift ;;
  esac
done

# 找到装有 mlx_qwen3_asr 的 Python（uv tool 安装的隔离环境）
find_qwen_python() {
  local cand shebang
  for cand in "$QWEN_ASR_PY" "$HOME/.local/share/uv/tools/mlx-qwen3-asr/bin/python" "$(command -v mlx-qwen3-asr 2>/dev/null || true)"; do
    [ -n "$cand" ] || continue
    if [ -f "$cand" ] && [ -x "$cand" ]; then
      shebang="$(head -1 "$cand" 2>/dev/null || true)"
      case "$shebang" in
        '#!'*) shebang="${shebang#'#!'}"; cand="${shebang%% *}" ;;
      esac
    fi
    [ -x "$cand" ] && [ ! -d "$cand" ] || continue
    if "$cand" -c 'import mlx_qwen3_asr' >/dev/null 2>&1; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

APPLE_TOOL="$HOME/.cache/subtitle-studio/asr_apple"
APPLE_TARGET="arm64-apple-macosx26.0"

detect_srt_lang() {
  python3 - "$1" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="ignore").read(200000)
if re.search(r"[\u3040-\u30ff]", text):
    print("ja")
elif re.search(r"[\uac00-\ud7af]", text):
    print("ko")
elif re.search(r"[\u4e00-\u9fff]", text):
    print("zh")
else:
    print("ja")
PY
}

# 软字幕封装：视频/音频流直接 copy，字幕轨标记为 default（默认显示，播放器字幕菜单可自由隐藏）
# 不覆盖原视频，输出 ${base}_带字幕.mp4 / .mkv；封装失败不影响已生成的 .zh.srt
mux_subtitle() {
  local video="$1" srt="$2" base="$3" fmt output acodec audio_note="" audio_args=(-c:a copy)
  [ -s "$srt" ] || { echo "封装跳过：中文字幕为空"; return 0; }
  fmt="$(ffprobe -v error -show_entries format=format_name -of default=nw=1:nk=1 "$video" 2>/dev/null || true)"
  acodec="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$video" 2>/dev/null || true)"
  case "$fmt" in
    *mp4*|*mov*)
      output="${base}_带字幕.mp4"
      if [ -n "$acodec" ] && [ "$acodec" != "aac" ]; then
        audio_args=(-c:a aac -b:a 192k)
        audio_note="；音频 $acodec → AAC"
      fi
      echo "封装字幕到视频（MP4 / mov_text，默认显示，可在播放器隐藏${audio_note}）..."
      if ffmpeg -nostdin -hide_banner -loglevel error -y -i "$video" -i "$srt" \
        -map 0:v:0 -map 0:a? -map 1:0 \
        -c:v copy "${audio_args[@]}" -c:s mov_text \
        -disposition:s:0 default -metadata:s:s:0 language=chi -movflags +faststart \
        "$output"; then
        echo "封装完成 → $output"
      else
        echo "封装失败（字幕文件已生成）：$output"
      fi
      ;;
    *)
      output="${base}_带字幕.mkv"
      # Matroska 不支持 cook（rmvb 常见音频）等编码，仅在不兼容时转 AAC；视频始终 copy
      case "$acodec" in
        ""|aac|flac|opus|vorbis|mp3|ac3|eac3|dts|alac|pcm_*) ;;
        *) audio_args=(-c:a aac -b:a 192k)
           audio_note="；音频 $acodec → AAC" ;;
      esac
      echo "封装字幕到视频（MKV / SRT 软字幕，默认显示，可在播放器隐藏${audio_note}）..."
      if ffmpeg -nostdin -hide_banner -loglevel error -y -i "$video" -i "$srt" \
        -map 0:v:0 -map 0:a? -map 1:0 \
        -c:v copy "${audio_args[@]}" -c:s srt \
        -disposition:s:0 default -metadata:s:s:0 language=chi \
        "$output"; then
        echo "封装完成 → $output"
      else
        echo "封装失败（字幕文件已生成）：$output"
      fi
      ;;
  esac
}

ensure_apple_tool() {
  local stamp src_hash
  if ! command -v swiftc >/dev/null 2>&1; then
    echo "缺少 swiftc：Apple 系统后端需要 Xcode Command Line Tools（xcode-select --install）。"
    exit 1
  fi
  if [ "$(uname -m)" != "arm64" ]; then
    echo "Apple 系统后端仅支持 Apple Silicon。"
    exit 1
  fi
  src_hash="$(shasum -a 256 "$SCRIPT_DIR/asr_apple.swift" | awk '{print $1}')"
  stamp="${src_hash}:${APPLE_TARGET}"
  if [ ! -x "$APPLE_TOOL" ] || [ "$(cat "$APPLE_TOOL.stamp" 2>/dev/null || true)" != "$stamp" ]; then
    echo "编译 Apple 系统后端工具..."
    mkdir -p "$(dirname "$APPLE_TOOL")"
    swiftc -O -disable-sandbox -parse-as-library -target "$APPLE_TARGET" \
      "$SCRIPT_DIR/asr_apple.swift" -o "$APPLE_TOOL.new" || { echo "Apple 后端编译失败"; exit 1; }
    mv "$APPLE_TOOL.new" "$APPLE_TOOL"
    printf '%s' "$stamp" > "$APPLE_TOOL.stamp"
  fi
}

# ffmpeg/ffprobe/python3/curl 始终需要；whisper-vad 仅在本地识别引擎且需要识别时检查
for c in ffmpeg ffprobe python3 curl; do
  command -v "$c" >/dev/null 2>&1 || { echo "缺少命令: $c"; exit 1; }
done

# 是否需要语音识别（只有常规视频输入时才需要下载语音模型；合并模式不识别）
needs_asr=0
for input in ${inputs[@]+"${inputs[@]}"}; do
  case "${input##*.}" in
    srt|SRT) ;;
    *) needs_asr=1 ;;
  esac
done
if [ "$needs_asr" -eq 1 ]; then
  case "$ASR_BACKEND" in
    cloud|apple) ;;
    *) command -v whisper-vad-speech-segments >/dev/null 2>&1 || { echo "缺少命令: whisper-vad-speech-segments"; exit 1; } ;;
  esac
fi

USE_QWEN=0
USE_CLOUD=0
USE_APPLE=0
QWEN_PY="$(find_qwen_python || true)"
if [ "$needs_asr" -eq 1 ]; then
  case "$ASR_BACKEND" in
    qwen)
      if [ -z "$QWEN_PY" ]; then
        echo "缺少 Qwen3-ASR 运行环境（mlx-qwen3-asr）。请执行：uv tool install \"mlx-qwen3-asr[aligner]\""
        echo "（或改用 Whisper：ASR_BACKEND=whisper）"
        exit 1
      fi
      USE_QWEN=1 ;;
    cloud)
      if [ -z "${LLM_API_KEY:-}" ]; then
        echo "云端识别缺少 API Key：请在「API 设置」填写（或设置 LLM_API_KEY）。"
        exit 1
      fi
      USE_CLOUD=1 ;;
    apple)
      ensure_apple_tool
      USE_APPLE=1 ;;
    whisper)
      USE_QWEN=0 ;;
    auto|*)
      # 默认：本机装了 Qwen3-ASR 就用它识别日语/韩语（准确率更高），否则回退 Whisper
      if [ -n "$QWEN_PY" ]; then
        USE_QWEN=1
      fi ;;
  esac
fi

if [ "$needs_asr" -eq 1 ] && [ "$USE_QWEN" -eq 0 ] && [ "$USE_CLOUD" -eq 0 ] && [ "$USE_APPLE" -eq 0 ]; then
  command -v whisper-cli >/dev/null 2>&1 || { echo "缺少命令: whisper-cli（brew install whisper-cpp）"; exit 1; }
fi

if [ "$needs_asr" -eq 1 ] && [ "$USE_CLOUD" -eq 0 ] && [ "$USE_APPLE" -eq 0 ]; then
  # VAD（Silero）用于跳过无对白/纯音乐片段，避免识别模型在静音或背景音乐上产生幻觉
  # 云端识别由服务端自行处理静音，无需本地 VAD 模型
  if [ ! -s "$VAD_MODEL_PATH" ]; then
    echo "首次运行：下载 VAD 语音检测模型（约 0.9MB）..."
    mkdir -p "$(dirname "$VAD_MODEL_PATH")"
    if ! curl -L --fail --retry 3 --retry-delay 2 -o "$VAD_MODEL_PATH.part" "$VAD_MODEL_URL"; then
      echo "镜像下载失败，尝试 huggingface.co ..."
      curl -L --fail --retry 3 --retry-delay 2 -o "$VAD_MODEL_PATH.part" "$VAD_MODEL_URL_FALLBACK"
    fi
    mv "$VAD_MODEL_PATH.part" "$VAD_MODEL_PATH"
  fi
  VAD_SIZE="$(stat -f%z "$VAD_MODEL_PATH" 2>/dev/null || echo 0)"
  if [ "$VAD_SIZE" -lt "$VAD_MIN_SIZE" ]; then
    echo "VAD 模型文件异常（$VAD_SIZE bytes），请删除 $VAD_MODEL_PATH 后重试。"
    exit 1
  fi

  if [ "$USE_QWEN" -eq 1 ]; then
    echo "语音识别引擎：Qwen3-ASR-1.7B（Apple Silicon 本地 MLX 模型）"
  else
    if [ ! -s "$MODEL_PATH" ]; then
      echo "首次运行：下载 whisper 高精度模型（约 3.1GB）..."
      mkdir -p "$(dirname "$MODEL_PATH")"
      if ! curl -L --fail --retry 3 --retry-delay 2 -o "$MODEL_PATH.part" "$MODEL_URL"; then
        echo "镜像下载失败，尝试 huggingface.co ..."
        curl -L --fail --retry 3 --retry-delay 2 -o "$MODEL_PATH.part" "$MODEL_URL_FALLBACK"
      fi
      mv "$MODEL_PATH.part" "$MODEL_PATH"
    fi
    MODEL_SIZE="$(stat -f%z "$MODEL_PATH" 2>/dev/null || echo 0)"
    if [ "$MODEL_SIZE" -lt "$MIN_MODEL_SIZE" ]; then
      echo "whisper 模型文件异常（$MODEL_SIZE bytes），请删除 $MODEL_PATH 后重试。"
      exit 1
    fi
  fi
fi

# 合并模式：直接把用户提供的 SRT 软字幕封装进视频，不识别、不翻译
if [ "${#merges[@]}" -gt 0 ]; then
  while [ "${#merges[@]}" -ge 2 ]; do
    mvideo="${merges[0]}"
    msrt="${merges[1]}"
    merges=("${merges[@]:2}")
    [ -f "$mvideo" ] || { echo "跳过（不是文件）: $mvideo"; continue; }
    [ -f "$msrt" ] || { echo "跳过（字幕不存在）: $msrt"; continue; }
    echo "==== 处理: $mvideo ===="
    echo "合并模式：直接封装 SRT 软字幕（不识别、不翻译）"
    mux_subtitle "$mvideo" "$msrt" "${mvideo%.*}"
  done
fi

# 翻译后端检查：仅常规生成任务需要；合并模式跳过
if [ "${#inputs[@]}" -eq 0 ]; then
  exit 0
fi
if [ "$TRANSLATE_BACKEND" = "apple" ]; then
  ensure_apple_tool
elif [ "$TRANSLATE_BACKEND" = "ollama" ]; then
  if ! curl -sf -m 2 "$OLLAMA_HOST/api/tags" >/dev/null 2>&1; then
    echo "启动 Ollama..."
    open -a Ollama >/dev/null 2>&1 || true
    for _ in {1..30}; do
      curl -sf -m 1 "$OLLAMA_HOST/api/tags" >/dev/null 2>&1 && break
      sleep 1
    done
  fi
  if ! curl -sf -m 3 "$OLLAMA_HOST/api/tags" | grep -q "\"name\":\"$OLLAMA_MODEL\""; then
    echo "拉取 Ollama 模型: $OLLAMA_MODEL"
    ollama pull "$OLLAMA_MODEL"
  fi
else
  [ -n "${LLM_BASE_URL:-}" ] || { echo "在线模式缺少 LLM_BASE_URL"; exit 1; }
  [ -n "${LLM_MODEL:-}" ] || { echo "在线模式缺少 LLM_MODEL"; exit 1; }
fi

for input in ${inputs[@]+"${inputs[@]}"}; do
  [ -f "$input" ] || { echo "跳过（不是文件）: $input"; continue; }
  case "$input" in
    *.*) ext="${input##*.}" ;;
    *)   ext="" ;;
  esac
  ext_lc="$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')"
  base="${input%.*}"
  # 拖入语言字幕（如 电影.ja.srt）时，输出 电影.zh.srt（去掉语言层后缀），放在源文件同目录
  stem_lang="$(python3 -c "
import re,sys
m=re.search(r'\.([A-Za-z]{2,3}(?:-[A-Za-z]{2,4})?)$', sys.argv[1])
print(m.group(1).lower() if m else '')
" "$base")"
  case "$stem_lang" in
    ja|ko|en|fr|de|es|ru|th|it|pt|zh-cn|zh-tw|zh-hans|zh-hant|chi|chs|cht)
      base="${base%.*}"
      ;;
  esac
  dst="${base}.zh.srt"

  echo "==== 处理: $input ===="

  if [ "$ext_lc" = "srt" ]; then
    case "$stem_lang" in
      zh|zh-cn|zh-tw|zh-hans|zh-hant|chi|chs|cht)
        echo "该字幕已是中文（${stem_lang}），无需翻译，跳过。"
        continue
        ;;
    esac
    src_srt="$input"
    echo "检测到 SRT，跳过语音识别。"
    if [ -n "$stem_lang" ]; then
      echo "字幕语言标记：$stem_lang → 输出 $dst"
    fi
    if [ "$MUX_VIDEO" = "1" ]; then
      echo "拖入的是 SRT，无对应视频可封装（仅输出中文字幕）。"
    fi
  else
    tmp="$(mktemp -d /tmp/autosubs.XXXXXX)"
    echo "抽取音频..."
    if ! ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" \
      -vn -ac 1 -ar 16000 -c:a pcm_s16le "$tmp/audio.wav"; then
      echo "抽取音频失败，无法读取该视频。"
      exit 1
    fi
    [ -s "$tmp/audio.wav" ] || { echo "抽取音频失败：音频为空"; exit 1; }

    # 16kHz 单声道 s16le = 32000 字节/秒，用文件大小算时长供界面显示进度
    dur_sec="$(($(stat -f%z "$tmp/audio.wav") / 32000))"
    printf '音频时长: %02d:%02d:%02d\n' $((dur_sec / 3600)) $(((dur_sec % 3600) / 60)) $((dur_sec % 60))

    if [ "$USE_CLOUD" -eq 1 ]; then
      echo "语音识别（语言: ${LANG_MODE}，云端 qwen-audio-3.0-asr-flash，音频将上传）..."
      # 云端高精度识别：按 240s 切段上传，字级时间戳还原 SRT。
      # 复用 LLM_BASE_URL / LLM_API_KEY；进度行格式与 whisper-cli 一致，界面可直接显示。
      if ! python3 -u "$SCRIPT_DIR/asr_cloud.py" "$tmp/audio.wav" "$tmp/asr.srt" \
        "$LANG_MODE" 2>"$tmp/whisper.log"; then
        echo "云端语音识别失败："
        tail -20 "$tmp/whisper.log"
        echo "临时文件保留在 $tmp"
        exit 1
      fi
    elif [ "$USE_APPLE" -eq 1 ]; then
      apple_lang="$LANG_MODE"
      if [ "$apple_lang" = "auto" ] || [ -z "$apple_lang" ]; then apple_lang="ja"; fi
      echo "语音识别（语言: ${apple_lang}，Apple 系统端侧 SpeechAnalyzer，全程离线）..."
      if ! "$APPLE_TOOL" asr "$tmp/audio.wav" "$tmp/asr.srt" "$apple_lang" 2>"$tmp/whisper.log"; then
        echo "Apple 端侧语音识别失败："
        tail -20 "$tmp/whisper.log"
        echo "首次使用需下载对应语言包：\"$APPLE_TOOL\" install --lang $apple_lang"
        echo "临时文件保留在 $tmp"
        exit 1
      fi
    elif [ "$USE_QWEN" -eq 1 ]; then
      echo "语音识别（语言: ${LANG_MODE}，Qwen3-ASR-1.7B + VAD 分块 + 原时间轴映射）..."
      # Qwen3-ASR：非 Whisper 架构的日语/韩语强模型；仍用 Silero VAD 过滤无对白片段，
      # 每块 <=25 秒，逐块识别后用 Qwen3-ForcedAligner 对齐并映射回原时间轴。
      # 进度行格式与 whisper-cli 相同（[时间 --> 时间] 文本），界面可直接显示。
      if ! "$QWEN_PY" -u "$SCRIPT_DIR/asr_qwen.py" "$tmp/audio.wav" "$tmp/asr.srt" \
        "$LANG_MODE" "$QWEN_ASR_MODEL" "$QWEN_ASR_ALIGNER" "$VAD_MODEL_PATH" 2>"$tmp/whisper.log"; then
        echo "语音识别失败："
        tail -20 "$tmp/whisper.log"
        echo "临时文件保留在 $tmp"
        exit 1
      fi
    else
      echo "语音识别（语言: ${LANG_MODE}，Whisper large-v3 + 分块 VAD + 原时间轴映射）..."
      # 旧做法用 whisper-cli 内置 --vad 一次处理整片：长音频会漏检中后段对白，且 VAD
      # 拼接后的时间映射会在长静音处把下一句开始时间错标到上一句结尾（单条跨几分钟）。
      # 现改为 asr_precise.py：分块检测人声 -> 只拼接人声区间识别 -> 按区间映射回原时间轴。
      # -mc 0 / -sns 仍用于抑制无对白片段的重复幻觉。
      if ! python3 -u "$SCRIPT_DIR/asr_precise.py" "$tmp/audio.wav" "$tmp/asr.srt" \
        "$MODEL_PATH" "$VAD_MODEL_PATH" "$LANG_MODE" 2>"$tmp/whisper.log"; then
        echo "语音识别失败："
        tail -20 "$tmp/whisper.log"
        echo "临时文件保留在 $tmp"
        exit 1
      fi
    fi
    src_srt="$tmp/asr.srt"
    [ -s "$src_srt" ] || { echo "识别失败，临时文件保留在 $tmp"; exit 1; }
    cue_count="$(grep -c -- '-->' "$src_srt" || true)"
    echo "识别完成，共 ${cue_count} 条字幕"

    # 同时输出一份原语言 SRT（如 .ja.srt / .ko.srt），方便对照或自行翻译
    # 可用 SUB_KEEP_ORIG=0 关闭
    if [ "${SUB_KEEP_ORIG:-1}" != "0" ]; then
      orig_lang="$LANG_MODE"
      if [ "$orig_lang" = "auto" ] || [ -z "$orig_lang" ]; then
        orig_lang="$(detect_srt_lang "$src_srt")"
      fi
      case "$orig_lang" in
        zh-cn|zh-tw|zh-hans|zh-hant) orig_lang="zh" ;;
      esac
      orig_dst="${base}.${orig_lang}.srt"
      cp "$src_srt" "$orig_dst"
      echo "原文字幕 → $orig_dst"
    fi
    KEEP_TMP="$tmp"
    if [ "${SUB_ASR_ONLY:-0}" = "1" ]; then
      echo "仅输出原语言字幕，跳过翻译。"
      echo "完成 → $orig_dst"
      rm -rf "$KEEP_TMP"
      unset KEEP_TMP
      continue
    fi
  fi

  if [ "$TRANSLATE_BACKEND" = "apple" ]; then
    apple_src="${LANG_MODE:-auto}"
    if [ "$apple_src" = "auto" ] || [ -z "$apple_src" ]; then
      # 文件名语言标记（如 .ja.srt）优先；无标记时按内容猜测
      if [ -n "$stem_lang" ] && [ "$stem_lang" != "chi" ] && [ "$stem_lang" != "chs" ] && [ "$stem_lang" != "cht" ]; then
        apple_src="$stem_lang"
      else
        apple_src="$(detect_srt_lang "$src_srt")"
      fi
    fi
    case "$apple_src" in
      zh-cn|zh-tw|zh-hans|zh-hant) apple_src="zh" ;;
    esac
    echo "翻译成中文（Apple 系统端侧翻译，全程离线）..."
    "$APPLE_TOOL" translate "$src_srt" "$dst" --source "$apple_src" --target zh-Hans
  elif [ "$TRANSLATE_BACKEND" = "openai" ]; then
    echo "翻译成中文（在线 API: ${LLM_MODEL}）..."
    python3 -u "$SCRIPT_DIR/translate_srt.py" "$src_srt" "$dst"
  else
    echo "翻译成中文（本地 Ollama: ${OLLAMA_MODEL}）..."
    python3 -u "$SCRIPT_DIR/translate_srt.py" "$src_srt" "$dst"
  fi

  if [ -n "${KEEP_TMP:-}" ]; then
    rm -rf "$KEEP_TMP"
    unset KEEP_TMP
  fi
  echo "完成 → $dst"
  echo "把该文件放在视频同目录、同名即可被 IINA 自动加载。"
  if [ "$ext_lc" != "srt" ] && [ "$MUX_VIDEO" = "1" ]; then
    mux_subtitle "$input" "$dst" "$base"
  fi
done
