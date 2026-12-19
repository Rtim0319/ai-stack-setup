#!/usr/bin/env bash
# ============================================================
#  Oracle VPS 本地 AI 工作站一鍵部署 (3 CPU / 18GB RAM / 無 GPU)
#  需求: Ubuntu/Debian, root
#  內容: 磁碟擴展 + swap + Ollama + Docker + Open WebUI + 模型下載
#  實測 (3 OCPU Ampere A1 / 17GB): qwen3:8b ~5 tok/s,
#  gpt-oss:20b ~1.8, qwen3-30b-a3b Q3 ~0.6 — 主力用 8b
# ============================================================
set -euo pipefail

# ---------- 設定區 (可自由增刪) ----------
MODELS=(
  "gpt-oss:20b"        # 強推理 (MXFP4, ~13GB, 3核 ~1.8 tok/s)
  "qwen3:8b"           # 快速聊天/寫code (Q4, ~5GB, 3核 ~5 tok/s)
  "lfm3-audio"         # 語音辨識+合成+翻譯, 含中文 (~1.7GB)
  "bge-m3"             # 中文 embedding (~1.2GB, 不用 RAG 可刪)
)
PULL_Q3_30B=1          # 另抓 Qwen3-30B-A3B Q3 (14GB, 最高品質但慢)
SWAP_SIZE_GB=8         # 兜底 swap
WEBUI_PORT=3000        # Open WebUI 對本機的 port
OLLAMA_CONTEXT=4096    # 預設 context (大模型 8k 會吃太多 RAM)
# -----------------------------------------

log(){ echo -e "\n\033[1;32m==> $*\033[0m"; }

# ---------- 0. 環境檢查 ----------
[[ $EUID -eq 0 ]] || { echo "請用 root 執行"; exit 1; }
command -v apt-get >/dev/null || { echo "此腳本只支援 Ubuntu/Debian (apt)。若是 Oracle Linux 請先告訴我。"; exit 1; }

ARCH=$(dpkg --print-architecture)
RAM_GB=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
echo "架構: $ARCH | RAM: ${RAM_GB}GB"
if [ "$RAM_GB" -lt 12 ]; then log "警告: RAM < 12GB, 建議只留 qwen3:8b + lfm3-audio"; fi

# ---------- 1. 基礎套件 ----------
log "安裝基礎套件"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl ca-certificates gnupg openssl cloud-guest-utils

# ---------- 2. 磁碟 (Oracle A1: 200GB 磁碟預設只分割 45GB) ----------
ROOT_DEV=$(df --output=source / | tail -1)
case "$ROOT_DEV" in
  /dev/*)
    if command -v growpart >/dev/null && command -v lsblk >/dev/null; then
      DISK_NAME=$(lsblk -ndo PKNAME "$ROOT_DEV" 2>/dev/null || true)
      PART_NAME=$(lsblk -npo NAME "$ROOT_DEV" 2>/dev/null | xargs -n1 basename 2>/dev/null || true)
      if [ -n "$DISK_NAME" ] && [ -n "$PART_NAME" ]; then
        FREE_SPACE=$(python3 - "$DISK_NAME" <<'PY'
import sys, json, subprocess
out = subprocess.run(["lsblk","-b","-J","-o","NAME,SIZE", f"/dev/{sys.argv[1]}"],
                     capture_output=True, text=True)
if out.returncode != 0:
    print(0); sys.exit(0)
try:
    d = json.loads(out.stdout)["blockdevices"][0]
    print(int(d["size"]) - sum(int(p["size"]) for p in d.get("children", [])))
except Exception:
    print(0)
PY
)
        if [ "${FREE_SPACE:-0}" -gt 21474836480 ]; then
          log "磁碟 /dev/$DISK_NAME 有 $((FREE_SPACE/1073741824))GB 未分割空間, 擴展根分割"
          if growpart "/dev/$DISK_NAME" "$PART_NAME"; then
            resize2fs "$ROOT_DEV" 2>/dev/null || xfs_growfs / 2>/dev/null || log "警告: 分割已擴但檔案系統 resize 失敗, 請手動執行 resize2fs $ROOT_DEV"
          fi
        else
          log "磁碟無明顯未分割空間, 略過"
        fi
      fi
    fi
  ;;
esac
FREE_GB=$(df --output=avail -BG / | tail -1 | tr -dc '0-9')
echo "/ 磁碟餘量: ${FREE_GB}GB"
if [ "$FREE_GB" -lt 50 ]; then log "警告: 磁碟餘量 < 50GB, 全部模型約需 37GB, 請考慮刪減"; fi

# ---------- 3. swap ----------
CURRENT_SWAP_MB=$(awk '/SwapTotal/{print int($2)}' /proc/meminfo)
if [ "${CURRENT_SWAP_MB:-0}" -lt 4096 ]; then
  log "新增 ${SWAP_SIZE_GB}GB swap (目前 ${CURRENT_SWAP_MB}MB)"
  fallocate -l ${SWAP_SIZE_GB}G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
else
  log "swap 已足夠 (${CURRENT_SWAP_MB}MB), 略過"
fi

# ---------- 4. Ollama ----------
if ! command -v ollama >/dev/null; then
  log "安裝 Ollama"
  curl -fsSL https://ollama.com/install.sh | sh
fi
log "設定 Ollama (單一平行、${OLLAMA_CONTEXT} context、5 分鐘後釋放模型)"
mkdir -p /etc/systemd/system/ollama.service.d
cat > /etc/systemd/system/ollama.service.d/ai-stack.conf <<EOF
[Service]
Environment="OLLAMA_HOST=127.0.0.1:11434"
Environment="OLLAMA_NUM_PARALLEL=1"
Environment="OLLAMA_CONTEXT_LENGTH=${OLLAMA_CONTEXT}"
Environment="OLLAMA_KEEP_ALIVE=5m"
EOF
systemctl daemon-reload
systemctl restart ollama
systemctl enable ollama
sleep 3
curl -sf http://127.0.0.1:11434/api/version && echo "  Ollama 啟動 OK"

# ---------- 5. Docker + Open WebUI ----------
if ! command -v docker >/dev/null; then
  log "安裝 Docker"
  apt-get install -y docker.io
  systemctl enable --now docker
fi
if docker ps -a --format '{{.Names}}' | grep -qx open-webui; then
  log "Open WebUI 容器已存在, 啟動中"
  docker start open-webui
else
  log "啟動 Open WebUI (首次拉映像約 2GB)"
  docker run -d \
    --name open-webui \
    --restart unless-stopped \
    --add-host=host.docker.internal:host-gateway \
    -e OLLAMA_BASE_URL=http://host.docker.internal:11434 \
    -e ENABLE_OLLAMA_API=true \
    -e WEBUI_SECRET_KEY="$(openssl rand -hex 32)" \
    -p 127.0.0.1:${WEBUI_PORT}:8080 \
    -v open-webui:/app/backend/data \
    ghcr.io/open-webui/open-webui:main
fi

# ---------- 6. 下載模型 ----------
log "下載模型 (已存在的會自動略過; 共約 23GB, 視頻寬 5~15 分鐘)"
for m in "${MODELS[@]}"; do
  echo -e "\n\033[1;33m--- ollama pull $m\033[0m"
  ollama pull "$m"
done

if [ "$PULL_Q3_30B" = "1" ] && ! ollama list | grep -q '^qwen3-30b-q3'; then
  log "下載 Qwen3-30B-A3B Q3_K_M (14GB, Ollama 官方無此量化, 從 HF 抓單檔 GGUF)"
  mkdir -p /root/models
  if [ ! -s /root/models/Qwen3-30B-A3B-Q3_K_M.gguf ]; then
    curl -fL --retry 3 -o /root/models/Qwen3-30B-A3B-Q3_K_M.gguf \
      "https://huggingface.co/unsloth/Qwen3-30B-A3B-GGUF/resolve/main/Qwen3-30B-A3B-Q3_K_M.gguf"
  fi
  echo "FROM /root/models/Qwen3-30B-A3B-Q3_K_M.gguf" > /root/models/Modelfile
  ollama create qwen3-30b-q3 -f /root/models/Modelfile
fi

# ---------- 7. 驗證 ----------
log "驗證服務"
curl -sf http://127.0.0.1:11434/api/version >/dev/null && echo "Ollama: OK"
for i in $(seq 1 24); do
  curl -sf "http://127.0.0.1:${WEBUI_PORT}" >/dev/null 2>&1 && break
  sleep 5
done
curl -sf "http://127.0.0.1:${WEBUI_PORT}" >/dev/null 2>&1 && echo "Open WebUI: OK" || echo "Open WebUI: 尚未就緒 (通常需 1~2 分鐘, 稍後再試)"
echo
ollama list

cat <<EOF

============================================================
 部署完成!

 1. 用 SSH 隧道存取 (建議, 不用開任何 port):
      ssh -L ${WEBUI_PORT}:127.0.0.1:${WEBUI_PORT} root@<你的VPS-IP>
      瀏覽器開 http://127.0.0.1:${WEBUI_PORT}
    第一次進入建立 admin 帳號, 模型會自動列出

 2. 模型速查 (3 核實測):
      qwen3:8b       ~5 tok/s    日常聊天/寫 code, 首選
      gpt-oss:20b    ~1.8 tok/s  強推理, 短問答
      qwen3-30b-q3   ~0.6 tok/s  品質最高, 長文/批處理

 3. 重要: 兩個大模型 (20b/30b) 不能同時駐留 17GB RAM,
    切換時 Ollama 不會自動卸載舊模型, 可能觸發 OOM。
    切換前先在終端機執行: ollama stop <舊模型>
    (qwen3:8b / lfm3-audio / bge-m3 可與任何模型共存)

 4. 切換模型後第一次請求需 40~60 秒 (權重從磁碟讀入),
    之後正常。

 5. (選用) 中文 RAG: Admin Settings > Settings >
    Document Indexing > Embedding Function 選 Ollama > bge-m3

 6. 語音: lfm3-audio 支援中文轉錄/合成, ollama run lfm3-audio

 7. 重啟後自動恢復: ollama 是 systemd 服務,
    Open WebUI 容器設了 unless-stopped

 安全注意: 不要把 11434 / ${WEBUI_PORT} 直接對外開 port
 (Ollama 本身無驗證機制); 要遠端直連請先架反向代理+帳號
============================================================
EOF
