# Hailo‑8 on Ubuntu + Frigate (Docker) — One‑Folder Setup

這份 README 說明如何用**同一個資料夾**中的腳本與 `.deb` 套件，在 Ubuntu 上安裝/對齊 **Hailo‑8 (PCIe)** 的驅動與 runtime，並在 **Frigate (Docker)** 中啟用 Hailo 加速。

> 你目前的檔案：  
> - `install_hailo_driver.sh`（你已更名的安裝腳本）  
> - `check_hailo_status.sh`（一鍵健檢）  
> - `hailort_4.21.0_amd64.deb`  
> - `hailort_4.23.0_amd64.deb`  
> - `hailort-pcie-driver_4.21.0_all.deb`  
> - `hailort-pcie-driver_4.23.0_all.deb`

建議版本：**4.21.0**（與 Frigate stable 對應最佳）。如需 4.23.0，請確保容器內 Frigate/HailoRT 也一致。

---

## 0) 安裝系統相依套件（僅需一次）

```bash
sudo apt update
sudo apt install -y dkms build-essential linux-headers-$(uname -r) \
                    pciutils usbutils curl ca-certificates
```

> - `dkms`/`build-essential`：編譯 kernel 模組  
> - `linux-headers-$(uname -r)`：**版本需與目前核心相同**  
> - `pciutils`：提供 `lspci` 以檢查 PCIe 裝置  
> - `ca-certificates`：確保 HTTPS 下載可靠（如未來需）

---

## 1) 安裝 / 對齊 Hailo 驅動與 Runtime

> **目標**：Driver 與 Library 版本一致（建議 4.21.0）

### A. 以 4.21.0 為例（建議）
```bash
# 在放置 .deb 及腳本的資料夾中執行
sudo ./install_hailo_driver.sh 4.21.0 .
```

### B. 切換到 4.23.0（如你之後使用相容的 Frigate 版本）
```bash
sudo ./install_hailo_driver.sh 4.23.0 .
```

> 安裝腳本會：
> - 移除舊版（含 DKMS）並清理殘檔  
> - 從本機 `.deb` 安裝 `hailort_${VER}_amd64.deb` 與 `hailort-pcie-driver_${VER}_all.deb`  
> - 嘗試載入 `hailo_pci` 模組（部分系統為 `hailo_pcie` 名稱）  
> - 執行 `hailortcli fw-control identify` 驗證版本一致性

---

## 2) 一鍵健檢

```bash
chmod +x check_hailo_status.sh
./check_hailo_status.sh
# 建議：sudo ./check_hailo_status.sh
```

**它會檢查：**  
- `/dev/hailo*` 是否存在（host 與 container）  
- kernel 模組是否載入、版本（`hailo_pci` / `hailo_pcie`）  
- driver / library 版本是否一致（透過 `modinfo` 與 `dpkg-query`）  
- `lspci -k` 是否顯示 `Kernel driver in use: hailo_pci`  
- Frigate 日誌是否顯示 `Starting detector: hailo / Connected to Hailo device` 等訊息

---

## 3) Docker Compose 設定（映射 /dev 與連線埠）

你的 `docker-compose.yml`（重點是映射 `/dev/hailo0`）：

```yaml
services:
  frigate:
    container_name: frigate
    image: ghcr.io/blakeblackshear/frigate:stable
    restart: unless-stopped
    privileged: true
    shm_size: "512mb"
    devices:
      - /dev/hailo0:/dev/hailo0          # ★ 讓容器可用 Hailo-8
      # 如需硬解，依平台加:
      # - /dev/dri/renderD128:/dev/dri/renderD128  # Intel VAAPI 例
    volumes:
      - /etc/localtime:/etc/localtime:ro
      - ./config:/config
      - ./storage:/media/frigate
      - type: tmpfs
        target: /tmp/cache
        tmpfs: { size: 1000000000 }
    ports:
      - "8971:8971"   # UI
      - "8554:8554"   # RTSP
      - "8555:8555/tcp"
      - "8555:8555/udp"
    environment:
      FRIGATE_RTSP_PASSWORD: "changeme"
```

> 啟動/重啟：
```bash
docker compose up -d
docker compose restart frigate
```

---

## 4) Frigate `config.yml` 偵測器設定

在 `./config/config.yml` 中加入（或確認）以下片段：

```yaml
detectors:
  hailo:
    type: hailo8l
    device: PCIe      # 或 USB，如果你是 USB 版本則改為 USB

# 可選：自訂模型（未指定時通常會自動抓預設 YOLOv6n.hef）
model:
  width: 320
  height: 320
  input_tensor: nhwc
  input_pixel_format: rgb
  input_dtype: int
  model_type: yolo-generic
  # path: /config/models/yolov6n.hef      # 本地路徑
  # 或
  # path: https://.../yolov6n.hef         # 遠端 URL（將快取到 /config/model_cache/hailo）

# 其它 camera / record / snapshots 等依你需求設定
```

儲存後，重啟 Frigate：
```bash
docker compose restart frigate
```

**驗證：**
```bash
docker logs -f frigate | grep -Ei 'hailo|detector'
# 期待看到：Starting detector: hailo / Connected to Hailo device / Model loaded successfully
```

---

## 5) 常見問題與排錯

### A. `HAILO_INVALID_DRIVER_VERSION(76)`
- 代表 **Driver 與 Library 版本不一致**。請用：  
  ```bash
  sudo ./install_hailo_driver.sh 4.21.0 .
  # 或 4.23.0，但請確保容器相容
  ```

### B. `modprobe: FATAL: Module hailo_pcie not found`
- 你的模組名稱可能是 `hailo_pci` 而非 `hailo_pcie`：  
  ```bash
  sudo modprobe hailo_pci
  ```
- 若仍失敗，重建 DKMS：  
  ```bash
  sudo apt install -y dkms build-essential linux-headers-$(uname -r)
  sudo dkms remove -m hailo_pci -v 4.21.0 --all || true
  sudo dkms add    -m hailo_pci -v 4.21.0
  sudo dkms build  -m hailo_pci -v 4.21.0
  sudo dkms install -m hailo_pci -v 4.21.0
  sudo depmod -a && sudo modprobe hailo_pci
  ```

### C. `/dev/hailo0` 不存在
- 確認驅動已載入：`lsmod | grep -i hailo`  
- 查看 `dmesg | grep -i hailo`  
- 確認 PCIe 有被綁定：`lspci -nn -k | grep -iA3 'Hailo\|1e60:'`  
- 重新啟動後再試：`sudo reboot`

### D. Secure Boot 問題
- 你目前是 **Disabled**，不影響。若為 Enabled，需自行簽章或關閉。

### E. 容器內看不到 `/dev/hailo0`
- 檢查 `docker-compose.yml` 是否有 devices 映射  
- 檢查容器權限（`privileged: true` 初期可行，穩定後可改最小權限）

### F. 如何判斷 Frigate 真的用到 Hailo
- `docker logs -f frigate` 有 `Starting detector: hailo / plugins.hailo8l / Connected to Hailo`  
- `./check_hailo_status.sh` 的 Frigate 區段會提示使用情況  
- UI → Debug 觀察推論延遲（Hailo 常見 5–15ms，CPU 通常 50–200ms+）  
- 觀察 `docker stats frigate` 的 CPU 下降

---

## 6) 恢復/切換版本的小抄

- 回到 4.21.0：  
  ```bash
  sudo ./install_hailo_driver.sh 4.21.0 .
  ```
- 切換 4.23.0：  
  ```bash
  sudo ./install_hailo_driver.sh 4.23.0 .
  ```
- 驗證：  
  ```bash
  sudo ./check_hailo_status.sh
  hailortcli fw-control identify
  ```

---

## 7) 檔案結構（建議）
```
/docker/frigate/hailo/
├─ install_hailo_driver.sh
├─ check_hailo_status.sh
├─ hailort_4.21.0_amd64.deb
├─ hailort_4.23.0_amd64.deb
├─ hailort-pcie-driver_4.21.0_all.deb
├─ hailort-pcie-driver_4.23.0_all.deb
└─ README.md  ← 本檔
```

---

## 8) 小提醒
- 升級 kernel 後，若 `hailo_pci` 模組載不進來，請**重新安裝/建置 DKMS** 或重跑 `install_hailo_driver.sh`。  
- 初期建議 `privileged: true`，確認穩定後再最小化權限。  
- 若進階需求（USB 版本 / 多 Hailo 卡 / 自訂 .hef 模型 / MOK 簽章），可再補充。

祝安裝順利，偵測超順！🚀
