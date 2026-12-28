# 家庭药箱（Family Medicine Box）

独立于任何平台的家庭药箱安卓 App + 自部署家庭同步服务器。家人各自安装 APK，填同一个服务器地址和家庭码，即可共享同一份药品数据。

## 功能

- 药品增删改查：药名、规格、用法用量、有效期、分类、数量/单位、用药人员（成员管理、全家共用）
- 药品照片与处方图片：拍照或相册选取，本地压缩保存，点开大图
- 过期提醒（已过期 / 30 天内）、库存不足提醒、本地通知（上午 9 点左右）
- 服药打卡：今日服药清单打卡/跳过/撤销、近 7 天记录、打卡自动扣库存
- 老人慢特病常用药：不打卡，按处方用量（每次用量 × 每日次数）和起算日期/数量推算预计剩余，预计用完前 5 天提醒挂号开药
- 家庭同步：药品/成员/打卡/照片同步到自部署服务器，多台手机按记录合并，删除同步
- JSON 导出/导入备份（含照片）

## 结构

- `app/` 安卓 App 源码（原生壳 + WebView 内嵌 HTML/JS，`app/assets/index.html` 是全部界面逻辑）
- `server/` 同步服务器（Node.js 单文件零依赖）与部署说明
- `build.sh` 手动构建脚本（aapt2 + javac + d8 + zipalign + apksigner，无 Gradle）

## 构建 APK

需要 JDK 17 与 Android SDK（platform 34、build-tools 34.0.0），把它们放到 `toolchain/jdk` 和 `toolchain/sdk`，或按你的环境改 `build.sh` 里的路径。

```bash
KEYSTORE_PASSWORD=你的签名密码 bash build.sh
```

首次构建会生成自签名 keystore（`keystore/medicine-box.jks`，已被 .gitignore 排除，**不要提交到仓库**）。后续升级必须用同一签名，否则无法覆盖安装。

## 部署同步服务器

见 `server/部署说明.md`：Ubuntu + Node + systemd + Nginx/Caddy 反代 HTTPS。家庭码是全家人共用的钥匙，请用长随机字符串，不要提交到仓库。

## 说明

- 拍照离线 OCR 预填（见下）；提醒为手机本地通知。
- 数据只存在你自己的服务器上，不经过任何第三方。

## 离线 OCR（v1.2 起）

拍照/选图后用 Tesseract（Tesseract4Android 4.9.0，JitPack）+ chi_sim 中文模型离线识别，预填药名、规格、有效期、用法用量（只填空字段，需人工核对）。构建前把 AAR 放到 `deps/tesseract4android-4.9.0.aar`（https://jitpack.io/cz/adaptech/tesseract4android/tesseract4android/4.9.0/tesseract4android-4.9.0.aar）。

## 服务器 OCR（v1.4 起，推荐）

在同步服务器上部署 RapidOCR（中文检测/识别/方向分类，支持竖排药名），App 拍照优先走服务器识别、失败回退离线 OCR：

```bash
sudo bash server/deploy-ocr.sh
```

脚本自包含（内嵌 ocr_server.py 与新版 server.js），装 Python venv + rapidocr-onnxruntime、建 systemd 服务 `medicine-box-ocr`（127.0.0.1:8788，不对外）、更新同步服务新增 `POST /api/recognize`（家庭码校验后转发）。验证：`curl http://127.0.0.1:8787/api/health` 里 `ocr:true`。
