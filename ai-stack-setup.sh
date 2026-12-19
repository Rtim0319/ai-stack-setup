#!/usr/bin/env bash
# ============================================================
#  Oracle VPS 本地 AI 工作站一鍵部署 (3 CPU / 18GB RAM / 無 GPU)
#  需求: Ubuntu/Debian, root, 磁碟餘量 > 60GB
#  內容: swap + Ollama + Docker + Open WebUI + 模型下載
# ============================================================
set -euo pipefail

# ---------- 設定區 (可自由增刪) ----------
MODELS=(
  "gpt-oss:20b"        # 主力聊天 (MXFP4, ~13GB)
  "qwen3:30b-a3b"      # 通用強模型 (Q4, ~17GB)
  "qwen3-coder:30b"    # 寫程式 (~18GB)
  "lfm3-audio"         # 語音辨識+合成+翻譯, 含中文 (~2GB)
  "bge-m3"             # 中文 embedding (~2.3GB, 不用 RAG 可刪)
)
SWAP_SIZE_GB=8          # RAM 18GB, 給 8GB swap 兜底
WEBUI_PORT=3000         # Open WebUI 對本機的 port
OLLAMA_CONTEXT=8192     # 預設 context 長度
# -----------------------------------------

log(){ echo -e "\n\033[1;32m==> $*\033[0m"; }

# ---------- 0. 環境檢查 ----------
[[ $EUID -eq 0 ]] || { echo "請用 root 執行"; exit 1; }
command -v apt-get >/dev/null || { echo "此腳本只支援 Ubuntu/Debian (apt)。若是 Oracle Linux 請先告訴我。"; exit 1; }

ARCH=$(dpkg --print-architecture)
RAM_GB=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
FREE_GB=$(df --output=avail -BG / | tail -1 | tr -dc '0-9')
echo "架構: $ARCH | RAM: ${RAM_GB}GB | / 磁碟餘量: ${FREE_GB}GB"
if [ "$FREE_GB" -lt 60 ]; then log "警告: 磁碟餘量 < 60GB, 全部模型約需 50GB, 請先刪減 MODELS"; fi
if [ "$RAM_GB" -lt 12 ]; then log "警告: RAM < 12GB, 30B 系列會很慢, 建議只留 gpt-oss:20b + 8B 模型"; fi

# ---------- 1. swap ----------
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

# ---------- 2. 基礎套件 ----------
log "安裝基礎套件"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl ca-certificates gnupg openssl

# ---------- 3. Ollama ----------
if ! command -v ollama >/dev/null; then
  log "安裝 Ollama"
  curl -fsSL https://ollama.com/install.sh | sh
fi
log "設定 Ollama (單一平行執行、8k context、15 分鐘後釋放模型)"
mkdir -p /etc/systemd/system/ollama.service.d
cat > /etc/systemd/system/ollama.service.d/ai-stack.conf <<EOF
[Service]
Environment="OLLAMA_HOST=127.0.0.1:11434"
Environment="OLLAMA_NUM_PARALLEL=1"
Environment="OLLAMA_CONTEXT_LENGTH=${OLLAMA_CONTEXT}"
Environment="OLLAMA_KEEP_ALIVE=15m"
EOF
systemctl daemon-reload
systemctl restart ollama
systemctl enable ollama
sleep 3
curl -sf http://127.0.0.1:11434/api/version && echo "  Ollama 啟動 OK"

# ---------- 4. Docker + Open WebUI ----------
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

# ---------- 5. 下載模型 ----------
log "下載模型 (已存在的會自動略過; 共約 52GB, 視頻寬 10~30 分鐘)"
for m in "${MODELS[@]}"; do
  echo -e "\n\033[1;33m--- ollama pull $m\033[0m"
  ollama pull "$m"
done

# ---------- 6. 驗證 ----------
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

 2. 第一次進入: 建立 admin 帳號, 模型會自動列出
    主力聊天用 gpt-oss:20b, 寫 code 切 qwen3-coder:30b

 3. (選用) 提升中文 RAG 品質:
    Admin Settings > Settings > Document Indexing
    > Embedding Function 選 Ollama > bge-m3

 4. 語音: lfm3-audio 支援中文轉錄/語音合成, 例:
    ollama run lfm3-audio   (對話模式, 也可 API 呼叫)

 5. 重啟後自動恢復: ollama 是 systemd 服務,
    Open WebUI 容器設了 unless-stopped

 安全注意: 不要把 11434 / ${WEBUI_PORT} 直接對外開 port
 (Ollama 本身無驗證機制); 要遠端直連請先架反向代理+帳號
============================================================
EOF
